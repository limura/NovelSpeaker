import XCTest
import RealmSwift
import IceCream
import SSZipArchive
import CloudKit
@testable import NovelSpeaker

@MainActor final class AIInferenceTest:XCTestCase {
    let text="花子は言った。「こんにちは」\n太郎は答えた。「おはよう」\n花子は笑った。「またね」"
    var people:[AIAnalysisPerson]{[.init(id:"p-a",name:"花子",speakerID:"fixed-voice"),.init(id:"p-b",name:"太郎",speakerID:"")]}
    func snapshot(_ value:String?=nil,protected:Set<NSRange>=[])throws->AIAnalysisSnapshot {
        let content=value ?? text
        return try .init(novelID:"synthetic-novel",chapter:1,content:content,people:people,ranges:ManualDialogueDetector.candidates(content).map(\.range),protectedRanges:protected)
    }
    func json(_ value:Any)throws->String{String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)}
    final class BatchModel:AITextCompleting {
        var requests:[String]=[],speakerIDs:[String]=[],failDialogue=true
        func complete(_ prompt:AIAnalysisPrompt)async throws->String {
            let input=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
            let body=input["page_text"] as! String
            let dictionary=input["dictionary"] as! [[String:Any]]
            requests.append((input["targets"] == nil ? "people:" : "dialogue:")+body)
            var result:[String:Any]
            if let targets=input["targets"] as? [[String:Any]] {
                let id=try XCTUnwrap(dictionary.first{$0["name"] as? String=="次郎"}?["id"] as? String);speakerIDs.append(id)
                if failDialogue && body.contains("次郎は続けた"){failDialogue=false;throw AIAnalysisError.incomplete}
                result=["assignments":targets.map{["quote_id":$0["quote_id"] as! String,"person_id":id]}]
            }else{result=["people":body.contains("次郎が登場") ? [["candidate_id":"new","name":"次郎","evidence":"次郎が登場"]] : []]}
            return String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        }
    }
    func testBatchVoiceRecommendationsShareSinglePageValidationAndResume()async throws {
        final class VoiceModel:AITextCompleting {
            var calls:[AIAnalysisPrompt]=[],failDialogue=true
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                calls.append(prompt)
                let input=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let body=try XCTUnwrap(input["page_text"] as? String)
                if let targets=input["targets"] as? [[String:Any]] {
                    XCTAssertNil(input["voice_candidates"])
                    if failDialogue{failDialogue=false;throw AIAnalysisError.quota}
                    return String(decoding:try JSONSerialization.data(withJSONObject:["assignments":targets.map{["quote_id":$0["quote_id"] as! String,"person_id":"UNKNOWN"]}]),as:UTF8.self)
                }
                let pool=try XCTUnwrap(input["voice_candidates"] as? [[String:String]]);XCTAssertEqual(pool.count,1)
                let id=try XCTUnwrap(pool.first?["candidate_id"]);XCTAssertEqual(Set(pool.first!.keys),["candidate_id","gender_impression","age_impression","voice_features","other_features"])
                let names=body.contains("新規甲") ? ["新規甲","新規乙","新規丙","花子"]:["新規丁"]
                let rows:[[String:Any]]=names.enumerated().map{index,name in
                    var row:[String:Any]=["candidate_id":"p\(index)","name":name,"evidence":name+"がいた"]
                    if name=="新規乙" {row["voice_candidate_id"]="UNKNOWN";row["voice_reason"]=""}
                    else if name=="新規丙" {row["avatar_id"]="invalid"}
                    else if name=="新規甲" {row["voice_candidate_id"]=id;row["voice_reason"]="七十歳の年齢印象"}
                    else {row["voice_candidate_id"]=id;row["voice_reason"]="落ち着いたセリフ";row["avatar_id"]=1}
                    return row
                }
                return String(decoding:try JSONSerialization.data(withJSONObject:["people":rows]),as:UTF8.self)
            }
        }
        let db=try realm();try seed(db);let novel="synthetic-novel"
        try db.write {
            for (name,allowed) in [("fixed-voice",true),("manual-voice",false)] {let row=RealmSpeakerSetting();row.name=name;row.type="AVSpeechSynthesizer";row.voiceIdentifier="";row.aiVoiceFeatures="synthetic";row.aiVoiceBinding=SpeakerAIProfile.binding(row);row.aiVoiceCandidate=allowed;db.add(row)}
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (i,body) in ["七十歳の新規甲がいた。新規乙がいた。新規丙がいた。花子がいた。「一」","黒髪の新規丁がいた。「静かにしましょう」"].enumerated(){RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:i+1,downloadDate:Date()))}
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)},rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let log=AIResponseLogStore(file:dir.appendingPathComponent("log.json"),responseRecording:{_ in false},successRecording:{_ in false}),store=AIBatchReviewStore(directory:dir.appendingPathComponent("draft")),model=VoiceModel()
        let initial=try AIBatchDraft.begin(first:1,last:2,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"synthetic")
        try store.save(initial)
        let singleModel=VoiceModel()
        let single=try await AIAnalysisRunner.run(snapshot:load(1),mode:.people,context:32000,client:singleModel,failureLog:log){_,_ in}
        XCTAssertEqual(singleModel.calls.count,1)
        XCTAssertEqual(single.people.count,4)
        XCTAssertEqual(single.people.first{$0.name=="新規甲"}?.voiceReason,"七十歳の年齢印象")
        XCTAssertNil(single.people.first{$0.name=="新規乙"}?.selectedVoice)
        let fallback=try XCTUnwrap(single.people.first{$0.name=="新規丙"})
        XCTAssertNil(fallback.selectedVoice);XCTAssertNil(fallback.recommendedArtwork);XCTAssertNotNil(fallback.avatarStyle)
        let existing=try XCTUnwrap(single.people.first{$0.name=="花子"})
        XCTAssertNil(existing.selectedVoice);XCTAssertNil(existing.recommendedArtwork);XCTAssertNil(existing.avatarStyle)
        do{_ = try await AIBatchRunner.run(initial,load:load,rule:rule,client:model,context:32000,failureLog:log,checkpoint:{try store.save($0)},progress:{_,_ in});XCTFail("expected quota") }catch{XCTAssertEqual(error as? AIAnalysisError,.quota)}
        var partial=try XCTUnwrap(store.load(novel));XCTAssertEqual(model.calls.count,2);XCTAssertEqual(partial.newPeople.count,3);XCTAssertEqual(model.calls.first?.system,singleModel.calls.first?.system);XCTAssertEqual(model.calls.first?.user,singleModel.calls.first?.user);XCTAssertEqual(model.calls.first?.outputBudget,singleModel.calls.first?.outputBudget);XCTAssertEqual(partial.pages[0].extractionVoices?.count,1)
        let a=try XCTUnwrap(partial.newPeople.first{$0.name=="新規甲"}),b=try XCTUnwrap(partial.newPeople.first{$0.name=="新規乙"}),c=try XCTUnwrap(partial.newPeople.first{$0.name=="新規丙"})
        XCTAssertEqual(a.recommendedVoice?.speakerID,"fixed-voice");XCTAssertEqual(a.voiceReason,"七十歳の年齢印象");XCTAssertNil(b.recommendedVoice);XCTAssertNil(c.recommendedVoice)
        XCTAssertEqual(try log.load().first?.details?["voiceRecommendation"],"requested=true; candidates=1");XCTAssertEqual(try log.load().first?.response,"")
        partial.personVoices=[a.id:"manual-voice"];try store.save(partial)
        let complete=try await AIBatchRunner.run(partial,load:load,rule:rule,client:model,context:32000,failureLog:log,checkpoint:{try store.save($0)},progress:{_,_ in})
        XCTAssertEqual(model.calls.count,5);XCTAssertEqual(complete.provisionalVoice(a),"manual-voice");XCTAssertEqual(complete.newPeople.count,4);XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.id))
        let d=try XCTUnwrap(complete.newPeople.first{$0.name=="新規丁"});XCTAssertEqual(d.recommendedVoice?.speakerID,"fixed-voice");XCTAssertEqual(d.voiceReason,"落ち着いたセリフ");XCTAssertEqual(d.avatarStyle?.artwork,1)
        try db.write{db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixed-voice")?.aiVoiceCandidate=false}
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyBatch(realm:db,draft:complete)})
        try db.write{db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"fixed-voice")?.aiVoiceCandidate=true}
        try db.write{_ = try AIAnalysisRealmStore.applyBatch(realm:db,draft:complete)}
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.id)?.speakerID,"manual-voice");XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:d.id)?.speakerID,"fixed-voice");XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.speakerID,"fixed-voice")
    }
    @MainActor func testActualAuthoredAIOutboundBuildsCommittedCurrentRowsForOfflinePeer() async throws {
        guard #available(iOS 16, *) else { throw XCTSkip("requires ordinary batch preview") }
        typealias Wire = AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver
        typealias Flow = AIAnalysisRealmStore.IsolatedCurrentPhase
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: path) }
        let wireRun = UUID()
        let source = try AIBatchOfflinePendingPreview(directory: path, managedAuthored: true, wireRun: wireRun)
        source.client.usesCrossPageBirth = true
        let initial = try [source.snapshot(1), source.snapshot(2)], novel = source.novelID, rule = try source.rule()
        let heads = try initial.map { snapshot in
            Authority.Head(page: .init(novelID: novel, chapter: snapshot.chapter, contentHash: snapshot.hash, ruleIdentity: rule),
                version: 1, token: try XCTUnwrap(snapshot.authoredGeneration))
        }
        let writer = try Wire(realm: source.realm)
        let peerTypes = source.realm.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type }
        let fixture = try IsolatedCurrentStateFixture(objectTypes: peerTypes)
        let peer = try fixture.open()
        let stories = initial.map {
            NovelSpeaker.Story(url: "", subtitle: "", content: $0.content, novelID: novel, chapterNumber: $0.chapter, downloadDate: Date())
        }
        let zipped = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode(stories)))
        let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "authored-source-wire-peer", data: zipped))
        let cleanup = asset.filePath
        defer { try? FileManager.default.removeItem(at: cleanup) }
        try peer.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule
            peer.add(book)
            let bulk = RealmStoryBulk(); bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1)
            bulk.novelID = novel; bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
            bulk.storyListAsset = asset; peer.add(bulk)
            for p in initial[0].people {
                let existing = RealmManualDialoguePerson(); existing.id = p.id; existing.novelID = novel; existing.name = p.name
                peer.add(existing)
            }
        }
        for head in heads {
            let authority = try Authority(realm: peer, authorizedHead: head)
            try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority, head: head)
        }
        // An independently set hand assignment stays canonical on the receiver.
        let protected = initial[0].quotes[1].range, hand = try XCTUnwrap(initial[0].people.first(where: { $0.name == "次郎" }))
        try peer.write {
            try ManualDialogueStore.setDialogueRanges(realm: peer, novelID: novel, chapter: 1, hash: heads[0].page.contentHash,
                ranges: [protected], kind: "person", personID: hand.id, speakerID: "")
        }

        let connection = try source.store.record(source.connection)
        func run(_ chapter: Int) async throws -> AIBatchDraft {
            var draft = try AIBatchDraft.begin(first: chapter, last: chapter, source: source.snapshot(chapter), rule: rule,
                connectionID: connection.id.uuidString, identity: connection.analysisIdentity, onePageEntry: true)
            draft.localPendingRunID = UUID().uuidString
            return try await AIBatchRunner.run(draft, load: { try source.snapshot($0,run:draft.localPendingRunID) },
                rule: source.rule, client: source.client, context: 16_000, failureLog: source.diagnostics,
                phaseAlreadySaved: { try source.saved($0,mode:$1) }, checkpoint: { try source.reviews.save($0) }) { _,_ in }
        }
        XCTAssertThrowsError(try writer.outbound(head: heads[0], includePeople: true, includeDialogue: true))
        try await source.publish(run(1))
        let born = try XCTUnwrap(source.realm.objects(RealmManualDialoguePerson.self).first(where: { $0.name == "小桃" }))
        try await source.publish(run(2))
        let first = try writer.outbound(head: heads[0], includePeople: true, includeDialogue: true)
        let second = try writer.outbound(head: heads[1], includePeople: true, includeDialogue: true)
        let firstCurrent = try writer.outboundCurrentDialogue(head: heads[0])
        let secondCurrent = try writer.outboundCurrentDialogue(head: heads[1])
        let firstPacket = try Wire.Envelope.decode(first), secondPacket = try Wire.Envelope.decode(second)
        let firstProposals = try JSONDecoder().decode(Wire.Dialogue.self, from: XCTUnwrap(firstPacket.dialogue))
        let needed = try JSONDecoder().decode(Wire.Dialogue.self, from: XCTUnwrap(secondPacket.dialogue))
        XCTAssertEqual(firstProposals.proposals.count, 1)
        XCTAssertEqual(try Flow.Envelope.decode(XCTUnwrap(secondPacket.people)).result, .zero)
        XCTAssertEqual(needed.proposals.count, 1)
        guard case .candidate(_, .person(let neededID), false) = needed.proposals[0].value else { return XCTFail("source did not emit real cross-page person") }
        XCTAssertEqual(neededID, born.id)
        let origin = try XCTUnwrap(source.realm.objects(RealmManualDialogueAssignment.self).first(where: { $0.personID == born.id }))
        XCTAssertFalse(String(decoding: try XCTUnwrap(firstPacket.dialogue), as: UTF8.self).contains(origin.id))

        let cancelled = Task { @MainActor in
            try writer.outbound(head: heads[0], includePeople: true, includeDialogue: true)
        }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("cancelled source escaped bytes") }
        catch is CancellationError {}
        let consumer = try Wire(realm: peer)
        var ack: [String] = []
        func deliver(_ bytes: Data) throws { try consumer.receive({bytes}, acknowledge: {ack.append($0)}) }
        XCTAssertThrowsError(try deliver(second)) { XCTAssertEqual($0 as? Flow.Failure, UUID(uuidString: born.id).map(Flow.Failure.missingReference)) }
        XCTAssertTrue(ack.isEmpty)
        XCTAssertTrue(peer.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        try deliver(first); try deliver(second)
        XCTAssertEqual(ack.count, 2)
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2]?.first?.personID, born.id)
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[1]?.first(where: { $0.range == protected })?.personID, hand.id)
        let onPeer = try XCTUnwrap(peer.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: born.id))
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(onPeer.avatarStyleJSON), ManualDialogueAvatarStyle.decode(born.avatarStyleJSON))

        // No outbound source bytes can escape uncommitted or locally edited values.
        source.realm.beginWrite()
        born.name = "一時的な未コミット変更"
        XCTAssertThrowsError(try writer.outbound(head: heads[0], includePeople: true, includeDialogue: true))
        source.realm.cancelWrite()
        XCTAssertEqual(try writer.outbound(head: heads[0], includePeople: true, includeDialogue: true), first)
        try source.settle(1, accept: true)
        XCTAssertEqual(born.aiReviewState, "")
        XCTAssertThrowsError(try writer.outbound(head: heads[0], includePeople: false, includeDialogue: true))
        let confirmed = try writer.outbound(head: heads[0], includePeople: true, includeDialogue: false)
        let settledSlots = try writer.outboundCurrentDialogue(head: heads[0])
        let settled = try Wire.CurrentDialogueCohort.decode(settledSlots)
        XCTAssertEqual(settled.result, .assignments)
        XCTAssertEqual(settled.decision, .confirmed)
        XCTAssertEqual(settled.currentSlots.first?.value, .human(.person(born.id)))
        try deliver(confirmed); try deliver(settledSlots)
        try deliver(firstCurrent); try deliver(first)
        XCTAssertEqual(onPeer.aiReviewState, "")
        XCTAssertEqual(onPeer.name, "小桃")
        XCTAssertEqual(peer.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1 AND aiReviewState = ''").count, 2)
        // Phase membership carries stable identity, not mutable person fields. An explicit
        // edit changes the original row on both persistent peers without replaying the birth.
        let personID = try XCTUnwrap(UUID(uuidString: born.id))
        let birth = try Flow.Envelope.decode(XCTUnwrap(firstPacket.people)).attempt
        let voice = UUID().uuidString
        func insertVoice(_ db: Realm) throws {
            try db.write {
                let setting = RealmSpeakerSetting(); setting.name = voice; setting.displayName = "検証専用"
                db.add(setting)
            }
        }
        try insertVoice(source.realm)
        let edit = try writer.editConfirmedPerson(head: heads[0], attempt: birth, id: personID,
            fields: .init(name: "小桃改", aliases: ["モモ"], speakerID: voice))
        let beforePerson = ack.count
        XCTAssertThrowsError(try deliver(edit), "voice dependency missing on peer")
        XCTAssertEqual(ack.count, beforePerson)
        XCTAssertEqual(onPeer.name, "小桃")
        try insertVoice(peer)
        try deliver(edit)
        XCTAssertEqual(onPeer.name, "小桃改")
        XCTAssertEqual(try CharacterAliases.decode(onPeer.aliasesJSON, canonical: onPeer.name), ["モモ"])
        XCTAssertEqual(onPeer.speakerID, voice)
        XCTAssertEqual(onPeer.id, personID.uuidString)
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(onPeer.avatarStyleJSON), ManualDialogueAvatarStyle.decode(born.avatarStyleJSON))
        let reopened = try fixture.open()
        XCTAssertEqual(reopened.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: born.id)?.speakerID, voice)
        XCTAssertEqual(try Wire(realm: reopened).outboundCurrentPerson(head: heads[0], attempt: birth, id: personID), edit)
        try deliver(first)
        XCTAssertEqual(onPeer.name, "小桃改", "old extraction replay must not restore the birth's fields")
        // Exact same initial state again, but a different edit token: delayed first edit is stale.
        let returned = try writer.editConfirmedPerson(head: heads[0], attempt: birth, id: personID,
            fields: .init(name: "小桃", aliases: [], speakerID: ""))
        try deliver(returned)
        try deliver(returned)
        XCTAssertThrowsError(try deliver(edit))
        XCTAssertEqual(onPeer.name, "小桃")
        XCTAssertEqual(onPeer.speakerID, "")
        let afterPeerEdit = try writer.editConfirmedPerson(head: heads[0], attempt: birth, id: personID,
            fields: .init(name: "変更競合", aliases: [], speakerID: ""))
        try peer.write { onPeer.name = "別の手動変更" }
        let beforeConflict = ack.count
        XCTAssertThrowsError(try deliver(afterPeerEdit))
        XCTAssertEqual(ack.count, beforeConflict)
        XCTAssertEqual(onPeer.name, "別の手動変更")
        XCTAssertThrowsError(try consumer.outboundCurrentPerson(head: heads[0], attempt: birth, id: personID))
        try source.realm.write { born.name = "手動改名" }
        XCTAssertThrowsError(try writer.outbound(head: heads[0], includePeople: true, includeDialogue: false))
        XCTAssertEqual(try writer.outboundCurrentDialogue(head: heads[0]), settledSlots)
        let edited = try XCTUnwrap(source.realm.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 2").first)
        try source.realm.write {
            try ManualDialogueStore.clearDialogueRanges(realm: source.realm, novelID: novel, chapter: 2,
                hash: heads[1].page.contentHash, ranges: [.init(location: edited.location, length: edited.length)])
        }
        XCTAssertThrowsError(try writer.outbound(head: heads[1], includePeople: false, includeDialogue: true))
        let clearedBytes = try writer.outboundCurrentDialogue(head: heads[1])
        let cleared = try Wire.CurrentDialogueCohort.decode(clearedBytes)
        XCTAssertEqual(cleared.result, .assignments, "explicit clear is not successful zero")
        XCTAssertEqual(cleared.currentSlots.first?.value, .humanClear)
        let partial = Wire.CurrentDialogueCohort(version: 2, head: cleared.head, attempt: cleared.attempt,
            replacingRejected: cleared.replacingRejected, result: cleared.result, decision: cleared.decision,
            receiptMembers: cleared.receiptMembers, currentSlots: [])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let beforePartial = ack.count
        XCTAssertThrowsError(try deliver(encoder.encode(partial)))
        XCTAssertEqual(ack.count, beforePartial)
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2]?.first?.personID, born.id)
        typealias Backend = AIReviewCloudBoundary.IsolatedCurrentAssignmentWire
        final class Tagged: CKRecord, @unchecked Sendable {
            var tag = ""
            override var recordChangeTag: String? { tag }
        }
        let container = "iCloud.com.limuraproducts.cloudkitoperationlab", account = String(repeating: "1", count: 64)
        let pin = AIReviewCloudBoundary.IsolatedIncarnationPin(container: container, environment: "Development",
            account: account, incarnation: UUID())
        let entitlements: [String: Any] = ["com.apple.developer.icloud-container-environment": "Development",
            "com.apple.developer.icloud-container-identifiers": [container], "com.apple.developer.icloud-services": ["CloudKit"]]
        var records: [CKRecord.ID: Tagged] = [:], tag = 0, writes: [Int] = []
        var headRace = false, hideSlot = false, tearRead = false
        var exceedLimit = false, networkReads = 0
        func clone(_ row: CKRecord, _ tag: String) -> Tagged {
            let copy = Tagged(recordType: row.recordType, recordID: row.recordID)
            copy["schemaVersion"] = row["schemaVersion"]; copy["payload"] = row["payload"]; copy.tag = tag
            return copy
        }
        func backend() throws -> Backend {
            try Backend(pin: pin, run: wireRun, entitlements: entitlements, lease: { true }, privateAccount: { account },
                supportsAtomicZone: { $0 == pin.physicalZone }, fetch: { id in
                    networkReads += 1
                    if hideSlot && id.recordName.hasPrefix("current-slot-") { throw CKError(.unknownItem) }
                    guard let row = records[id] else { throw CKError(.unknownItem) }
                    if tearRead && id.recordName.hasPrefix("current-slot-"),
                       let headID = records.keys.first(where: { $0.recordName.hasPrefix("current-head-") }) {
                        tag += 1
                        records[headID] = records[headID].map { clone($0, "tag-\(tag)") }
                        tearRead = false
                    }
                    return clone(row, row.tag)
                }, save: { rows, policy, atomic in
                    XCTAssertEqual(policy, .ifServerRecordUnchanged); XCTAssertTrue(atomic)
                    XCTAssertTrue(rows.allSatisfy { $0.recordID.zoneID == pin.physicalZone })
                    writes.append(rows.count)
                    if exceedLimit { exceedLimit = false; throw CKError(.limitExceeded) }
                    let head = try XCTUnwrap(rows.first)
                    if headRace {
                        let prior = try XCTUnwrap(records[head.recordID])
                        tag += 1; records[head.recordID] = clone(prior, "tag-\(tag)")
                        headRace = false
                    }
                    let conflicts = Set(rows.filter { $0.recordChangeTag != records[$0.recordID]?.recordChangeTag }.map(\.recordID))
                    if !conflicts.isEmpty {
                        return Dictionary(uniqueKeysWithValues: rows.map { ($0.recordID,
                            .failure(CKError(conflicts.contains($0.recordID) ? .serverRecordChanged : .batchRequestFailed))) })
                    }
                    return Dictionary(uniqueKeysWithValues: rows.map { row in
                        tag += 1; let next = clone(row, "tag-\(tag)"); records[row.recordID] = next
                        return (row.recordID, .success(next))
                    })
                })
        }
        let cloudWriter = try backend(), cloudReader = try backend()
        let wireHead = heads[1], id = cloudWriter.headID(wireHead)
        let descriptor = Backend.BodyDescriptor(id: UUID(), byteCount: initial[1].content.utf8.count,
            digest: AIAnalysisSnapshot.digest(initial[1].content))
        records[id] = try clone(cloudWriter.record(Backend.HeadValue(head: wireHead, writeNonce: UUID(), body: descriptor), id: id), "seed")
        let receiptID = cloudWriter.dialogueReceiptID(wireHead)
        var backendAcks: [String] = []
        func readCloud() async throws {
            try await cloudReader.receiveDialogue(under: wireHead, into: consumer, acknowledge: { backendAcks.append($0) })
        }
        // Advance the head tag inside CAS: no slots or receipt commit on conflict.
        headRace = true
        do {
            _ = try await cloudWriter.publishDialogue(clearedBytes, under: wireHead)
            XCTFail("stale head batch committed")
        } catch { XCTAssertEqual(error as? Backend.Failure, .conflict) }
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[receiptID])
        let providerCallsBeforeRetry = source.client.completed
        exceedLimit = true
        do {
            _ = try await cloudWriter.publishDialogue(clearedBytes, under: wireHead)
            XCTFail("limitExceeded was accepted as a remote completion")
        } catch { XCTAssertEqual((error as? CKError)?.code, .limitExceeded) }
        XCTAssertNil(records[receiptID])
        XCTAssertEqual(records.count, 1)
        let reopenedSource = try Realm(configuration: source.realm.configuration)
        let recoveredWriter = try Wire(realm: reopenedSource)
        XCTAssertEqual(reopenedSource.objects(RealmManualDialogueAIPhaseReceipt.self).count, 4)
        XCTAssertTrue(reopenedSource.objects(RealmManualDialogueAIPhaseReceipt.self).contains {
            $0.chapter == 1 && $0.phase == AIAnalysisMode.dialogue.rawValue && $0.disposition == "confirmed"
        })
        XCTAssertNil(ManualDialogueSettings.load(realm: reopenedSource, novelID: novel, cache: .init()).byPage[2])
        let retryBytes = try recoveredWriter.outboundCurrentDialogue(head: wireHead)
        XCTAssertEqual(retryBytes, clearedBytes)
        let saved = try await cloudWriter.publishDialogue(retryBytes, under: wireHead)
        XCTAssertEqual(source.client.completed, providerCallsBeforeRetry)
        XCTAssertEqual(saved, clearedBytes)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(writes, [3, 3, 3])
        hideSlot = true
        do { try await readCloud(); XCTFail("partial cohort reached the second peer") }
        catch { XCTAssertEqual((error as? CKError)?.code, .unknownItem) }
        hideSlot = false; tearRead = true
        do { try await readCloud(); XCTFail("racing cohort advanced the ACK") }
        catch { XCTAssertEqual(error as? Backend.Failure, .stale) }
        XCTAssertTrue(backendAcks.isEmpty)
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2]?.first?.personID, born.id)
        try await readCloud()
        XCTAssertEqual(backendAcks, [Wire.digest(clearedBytes)])
        XCTAssertNil(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2])
        try await readCloud()
        XCTAssertEqual(backendAcks.count, 2)
        try deliver(clearedBytes)
        XCTAssertNil(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2])
        let quote = initial[1].quotes[0]
        try peer.write {
            try ManualDialogueStore.setDialogueRanges(realm: peer, novelID: novel, chapter: 2,
                hash: heads[1].page.contentHash, ranges: [quote.range], kind: "person", personID: hand.id, speakerID: "")
            onPeer.name = "端末側で確定後に改名"
        }
        try deliver(clearedBytes)
        try source.settle(2, accept: false)
        let rejected = try writer.outboundCurrentDialogue(head: heads[1])
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(rejected).decision, .rejected)
        let cloudRejected = try await cloudWriter.publishDialogue(rejected, under: wireHead)
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(cloudRejected).decision, .rejected)
        XCTAssertEqual(writes.last, 2, "unchanged slot isn't resent; head and current receipt are updated")
        let cloudLate = try await cloudWriter.publishDialogue(secondCurrent, under: wireHead)
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(cloudLate).decision, .rejected)
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(cloudLate).currentSlots.first?.value, .humanClear)
        XCTAssertEqual(writes.last, 1, "exact current replay saves only the nonce guard")
        try await readCloud()
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2]?.first?.personID, hand.id)
        try deliver(rejected); try deliver(clearedBytes)
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[2]?.first?.personID, hand.id)
        XCTAssertEqual(onPeer.name, "端末側で確定後に改名")
        XCTAssertEqual(onPeer.aiReviewState, "")
        XCTAssertEqual(source.client.completed, 4)
        XCTAssertEqual(ack.count, beforePartial + 4)
        XCTAssertEqual(peer.objects(RealmManualDialogueAIPhaseReceipt.self).count, 4)
        // 25 genuine detector-eligible quotes from fictional text; the
        // codec can express them, but the transaction bound holds whole phases.
        typealias Assignment = AIReviewCloudBoundary.CurrentAssignment
        let manyBody = (1...33).map { "甲は言った。「検証\($0)です」" }.joined(separator: "\n")
        let manyRule = try XCTUnwrap(DialogueDetectionRule(rawValue: rule))
        let manyRanges = ManualDialogueDetector.candidates(manyBody, rule: manyRule).map(\.range)
        XCTAssertEqual(manyRanges.count, 33)
        let manyHead = Backend.Head(page: .init(novelID: novel, chapter: 3, contentHash: ManualDialogueDetector.hash(manyBody),
            ruleIdentity: rule), version: 1, token: UUID())
        let manyKey = cloudWriter.headID(manyHead)
        records[manyKey] = try clone(cloudWriter.record(Backend.HeadValue(head: manyHead, writeNonce: UUID(),
            body: .init(id: UUID(), byteCount: manyBody.utf8.count, digest: AIAnalysisSnapshot.digest(manyBody))), id: manyKey), "boundary-seed")
        let boundaryReceipt = cloudWriter.dialogueReceiptID(manyHead)
        let boundaryWriter = UUID(), boundaryAttempt = UUID()
        func boundaryBytes(_ count: Int, head: Backend.Head? = nil) throws -> Data {
            let head = head ?? manyHead
            let states = manyRanges.prefix(count).map { range in
                Assignment.State(slot: .init(page: head.page, location: range.location, length: range.length),
                stamp: .init(revision: 1, writer: boundaryWriter),
                value: .candidate(id: UUID(), speaker: .person(born.id), rejected: false), generation: head.token)
            }
            return try Wire.CurrentDialogueCohort(version: 2, head: head, attempt: boundaryAttempt,
                replacingRejected: nil, result: .assignments, decision: .pending,
                receiptMembers: states.map(Wire.Member.init(proposal:)), currentSlots: states).encoded()
        }
        let beforeBoundary = writes.count, beforeFetch = networkReads
        for count in [17, 25] {
            let bytes = try boundaryBytes(count)
            XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(bytes).currentSlots.count, count)
            do {
                _ = try await cloudWriter.publishDialogue(bytes, under: manyHead)
                XCTFail("over-limit page was partly published")
            } catch { XCTAssertEqual(error as? Backend.Failure, .invalid) }
            XCTAssertEqual(writes.count, beforeBoundary)
            XCTAssertEqual(networkReads, beforeFetch)
            XCTAssertNil(records[boundaryReceipt])
        }
        let published16 = try await cloudWriter.publishDialogue(boundaryBytes(16), under: manyHead)
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(published16).currentSlots.count, 16)
        XCTAssertEqual(writes.last, 18)
        XCTAssertNotNil(records[boundaryReceipt])
        // Compact V2 can read the exact V1 receipt without changing it.
        // Add new bodies in the second bulk so chapters 1 and 2 remain untouched.
        let extraChapters = [3, 101, 102]
        let expandedStories = extraChapters.map { n in
            NovelSpeaker.Story(url: "", subtitle: "", content: manyBody, novelID: novel, chapterNumber: n, downloadDate: Date())
        }
        var extraAssets: [URL] = []
        defer { for file in extraAssets { try? FileManager.default.removeItem(at: file) } }
        func stagePeerBulk(_ chapter: Int, _ values: [NovelSpeaker.Story]) throws {
            let bytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode(values)))
            let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "compact-wire-fixture", data: bytes))
            extraAssets.append(asset.filePath)
            let id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: chapter)
            try peer.write {
                let bulk = RealmStoryBulk()
                bulk.id = id; bulk.novelID = novel
                bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: id)
                bulk.storyListAsset = asset; peer.add(bulk, update: .modified)
            }
        }
        try stagePeerBulk(1, stories + [expandedStories[0]])
        try stagePeerBulk(101, Array(expandedStories.dropFirst()))
        func enrollPeer(_ head: Backend.Head) throws {
            let authority = try Authority(realm: peer, authorizedHead: head)
            try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority, head: head)
        }
        try enrollPeer(manyHead)
        try await cloudReader.receiveDialogue(under: manyHead, into: consumer, format: .compactV2, acknowledge: { _ in })
        XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[3]?.count, 16)
        XCTAssertEqual(writes.last, 18)

        for (chapter, count) in [(101, 25), (102, 32)] {
            let head = Backend.Head(page: .init(novelID: novel, chapter: chapter, contentHash: manyHead.page.contentHash,
                ruleIdentity: rule), version: 1, token: UUID())
            try enrollPeer(head)
            let hid = cloudWriter.headID(head), rid = cloudWriter.dialogueReceiptID(head)
            records[hid] = try clone(cloudWriter.record(Backend.HeadValue(head: head, writeNonce: UUID(),
                body: .init(id: UUID(), byteCount: manyBody.utf8.count, digest: AIAnalysisSnapshot.digest(manyBody))), id: hid), "compact-seed")
            if count == 32 {
                let over = try boundaryBytes(33, head: head)
                let readCount = networkReads, writeCount = writes.count
                do {
                    _ = try await cloudWriter.publishDialogue(over, under: head, format: .compactV2)
                    XCTFail("33-slot compact cohort reached the backend")
                } catch { XCTAssertEqual(error as? Backend.Failure, .invalid) }
                XCTAssertEqual(networkReads, readCount); XCTAssertEqual(writes.count, writeCount); XCTAssertNil(records[rid])
            }
            let compact = try boundaryBytes(count, head: head)
            let published = try await cloudWriter.publishDialogue(compact, under: head, format: .compactV2)
            XCTAssertEqual(published, compact); XCTAssertEqual(writes.last, count + 2)
            let payload = try XCTUnwrap(records[rid]?["payload"] as? Data)
            XCTAssertLessThanOrEqual(payload.count, 8192)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
            XCTAssertEqual(object["v"] as? Int, 2)
            print("COMPACT_RECEIPT slots=\(count) bytes=\(payload.count) saves=\(count + 2)")
            var applied = 0
            do {
                try await cloudReader.receiveDialogue(under: head, into: consumer, acknowledge: { _ in applied += 1 })
                XCTFail("V1-only reader accepted compact V2")
            } catch {}
            let good = try XCTUnwrap(records[rid])
            let noncanonical = clone(good, good.tag)
            noncanonical["payload"] = payload + Data([0x20])
            records[rid] = noncanonical
            do {
                try await cloudReader.receiveDialogue(under: head, into: consumer, format: .compactV2, acknowledge: { _ in applied += 1 })
                XCTFail("noncanonical compact receipt was acknowledged")
            } catch { XCTAssertEqual(error as? Backend.Failure, .invalid) }
            let oversized = clone(good, good.tag)
            oversized["payload"] = Data(repeating: 0x20, count: 8193)
            records[rid] = oversized
            do {
                try await cloudReader.receiveDialogue(under: head, into: consumer, format: .compactV2, acknowledge: { _ in applied += 1 })
                XCTFail("over-budget receipt was acknowledged")
            } catch { XCTAssertEqual(error as? Backend.Failure, .invalid) }
            records[rid] = good
            hideSlot = true
            do {
                try await cloudReader.receiveDialogue(under: head, into: consumer, format: .compactV2, acknowledge: { _ in applied += 1 })
                XCTFail("partial compact cohort was acknowledged")
            } catch { XCTAssertEqual((error as? CKError)?.code, .unknownItem) }
            hideSlot = false
            XCTAssertEqual(applied, 0)
            XCTAssertNil(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[chapter])
            XCTAssertTrue(peer.objects(RealmManualDialogueAIPhaseReceipt.self).filter("chapter = %@", chapter).isEmpty)
            try await cloudReader.receiveDialogue(under: head, into: consumer, format: .compactV2, acknowledge: { _ in applied += 1 })
            XCTAssertEqual(applied, 1)
            XCTAssertEqual(ManualDialogueSettings.load(realm: peer, novelID: novel, cache: .init()).byPage[chapter]?.count, count)
            XCTAssertEqual(peer.objects(RealmManualDialogueAIPhaseReceipt.self).filter("chapter = %@", chapter).count, 1)
        }
        let peerCurrent = try consumer.outboundCurrentDialogue(head: heads[1])
        XCTAssertEqual(try Wire.CurrentDialogueCohort.decode(peerCurrent).currentSlots.first?.value, .human(.person(hand.id)))
        var sourceAck = 0
        try writer.receive({ peerCurrent }, acknowledge: { _ in sourceAck += 1 })
        XCTAssertEqual(sourceAck, 1)
        XCTAssertEqual(ManualDialogueSettings.load(realm: source.realm, novelID: novel, cache: .init()).byPage[2]?.first?.personID, hand.id)
        XCTAssertEqual(born.name, "手動改名")
        // Current people receipt and birth use exact same-zone conditional
        // records. A second isolated Realm starts with only the confirmed cast.
        var branchAssets:[URL]=[]
        defer{for file in branchAssets{try? FileManager.default.removeItem(at:file)}}
        func peoplePeer() throws -> (IsolatedCurrentStateFixture, Realm) {
            let f=try IsolatedCurrentStateFixture(objectTypes:peerTypes),db=try f.open()
            let branchAsset=try XCTUnwrap(CreamAsset.create(objectID:UUID().uuidString,propName:"people-wire-peer",data:zipped))
            branchAssets.append(branchAsset.filePath)
            try db.write {
                let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule;db.add(book)
                let bulk=RealmStoryBulk();bulk.id=RealmStoryBulk.CreateUniqueBulkID(novelID:novel,chapterNumber:1)
                bulk.novelID=novel;bulk.chapterNumber=RealmStoryBulk.StoryIDToChapterNumber(storyID:bulk.id)
                bulk.storyListAsset=branchAsset;db.add(bulk)
                for p in initial[0].people {let row=RealmManualDialoguePerson();row.id=p.id;row.novelID=novel;row.name=p.name;db.add(row)}
            }
            for head in heads {let auth=try Authority(realm:db,authorizedHead:head);try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(auth,head:head)}
            return (f,db)
        }
        let (freshPeopleFixture,freshPeople)=try peoplePeer()
        defer{withExtendedLifetime(freshPeopleFixture){}}
        let pendingPeopleBytes=try Wire.Envelope(version:1,head:heads[0],people:firstPacket.people,peopleDecision:.pending,
            dialogue:nil,dialogueDecision:nil).encoded()
        let ph=heads[0],phid=cloudWriter.headID(ph)
        records[phid]=try clone(cloudWriter.record(Backend.HeadValue(head:ph,writeNonce:UUID(),
            body:.init(id:UUID(),byteCount:initial[0].content.utf8.count,digest:AIAnalysisSnapshot.digest(initial[0].content))),id:phid),"people-seed")
        let prid=cloudWriter.peopleReceiptID(ph),bid=cloudWriter.personBirthID(personID)
        headRace=true
        do{_ = try await cloudWriter.publishPeople(pendingPeopleBytes,under:ph);XCTFail("people batch escaped stale head")}
        catch{XCTAssertEqual(error as? Backend.Failure,.conflict)}
        XCTAssertNil(records[prid]);XCTAssertNil(records[bid])
        let pendingSaved=try await cloudWriter.publishPeople(pendingPeopleBytes,under:ph)
        XCTAssertEqual(pendingSaved,pendingPeopleBytes);XCTAssertEqual(writes.last,3)
        let validRecords=records
        let freshReceiver=try Wire(realm:freshPeople)
        var receivedPeople=0
        do{try freshReceiver.receive({firstCurrent},acknowledge:{_ in XCTFail("dialogue ACK before birth")});XCTFail("no reference hold")}
        catch{XCTAssertEqual(error as? Flow.Failure,.missingReference(personID))}
        records[bid]=nil
        do{
            try await cloudReader.receivePeople(under:ph,into:freshReceiver,acknowledge:{_ in receivedPeople+=1})
            XCTFail("missing birth reached receiver")
        }catch{XCTAssertEqual((error as? CKError)?.code,.unknownItem)}
        XCTAssertTrue(freshPeople.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        XCTAssertEqual(receivedPeople,0)
        records=validRecords
        try await cloudReader.receivePeople(under:ph,into:freshReceiver,acknowledge:{_ in receivedPeople+=1})
        let imported=try XCTUnwrap(freshPeople.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:born.id))
        XCTAssertEqual(imported.aiReviewState,"pending")
        try freshReceiver.receive({firstCurrent},acknowledge:{_ in})
        XCTAssertEqual(ManualDialogueSettings.load(realm:freshPeople,novelID:novel,cache:.init()).byPage[1]?.first?.personID,born.id)
        let confirmedSaved=try await cloudWriter.publishPeople(confirmed,under:ph)
        XCTAssertEqual(confirmedSaved,confirmed);XCTAssertEqual(writes.last,2)
        try await cloudReader.receivePeople(under:ph,into:freshReceiver,acknowledge:{_ in receivedPeople+=1})
        XCTAssertEqual(imported.aiReviewState,"")
        try freshPeople.write {imported.name="端末の手動名"}
        let latePeople=try await cloudWriter.publishPeople(pendingPeopleBytes,under:ph)
        XCTAssertEqual(latePeople,confirmed)
        try await cloudReader.receivePeople(under:ph,into:freshReceiver,acknowledge:{_ in receivedPeople+=1})
        XCTAssertEqual(imported.name,"端末の手動名")
        XCTAssertEqual(receivedPeople,3)

        let declined=try Wire.Envelope(version:1,head:ph,people:firstPacket.people,peopleDecision:.rejected,dialogue:nil,dialogueDecision:nil).encoded()
        do{_ = try await cloudWriter.publishPeople(declined,under:ph);XCTFail("conflicting terminal receipt")}
        catch{XCTAssertEqual(error as? Backend.Failure,.conflict)}
        // Independent synthetic branch which actually saw a rejection first.
        records=validRecords
        let declinedSaved=try await cloudWriter.publishPeople(declined,under:ph)
        XCTAssertEqual(declinedSaved,declined);XCTAssertNotNil(records[bid])
        let (declinedFixture,declinedDB)=try peoplePeer()
        defer{withExtendedLifetime(declinedFixture){}}
        let declinedReceiver=try Wire(realm:declinedDB)
        try await cloudReader.receivePeople(under:ph,into:declinedReceiver,acknowledge:{_ in})
        let retained=try XCTUnwrap(declinedDB.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:born.id))
        XCTAssertFalse(retained.isDeleted);XCTAssertEqual(retained.aiReviewState,"rejected")
        let stillDeclined=try await cloudWriter.publishPeople(pendingPeopleBytes,under:ph)
        XCTAssertEqual(stillDeclined,declined)
        let empty=try Wire.Envelope(version:1,head:heads[1],people:secondPacket.people,peopleDecision:.confirmed,
            dialogue:nil,dialogueDecision:nil).encoded()
        let emptySaved=try await cloudWriter.publishPeople(empty,under:heads[1])
        XCTAssertEqual(emptySaved,empty);XCTAssertEqual(writes.last,2)
        try await cloudReader.receivePeople(under:heads[1],into:declinedReceiver,acknowledge:{_ in})
        let emptyReceipt=try XCTUnwrap(declinedDB.objects(RealmManualDialogueAIPhaseReceipt.self).filter("chapter = 2 AND phase = %@",AIAnalysisMode.people.rawValue).first)
        XCTAssertEqual(emptyReceipt.personIDsJSON,"[]");XCTAssertEqual(emptyReceipt.disposition,"confirmed")

    }

    @MainActor func testManagedAuthoredOfflineAIUsesOrdinaryPhasesRowsAndGeneration() async throws {
        guard #available(iOS 16, *) else{throw XCTSkip("requires the ordinary batch view")}
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let preview = try AIBatchOfflinePendingPreview(directory: folder, managedAuthored: true)
        let db = preview.realm, novel = preview.novelID
        let screen = preview.pageView(1)
        XCTAssertNotNil(screen.offlineScope)
        let initialHand = try XCTUnwrap(db.objects(RealmManualDialogueAssignment.self).first)
        let handID = initialHand.id, handPerson = initialHand.personID
        let connection = try preview.store.record(preview.connection)
        func begin(_ first: Int, _ last: Int, _ phases: AIBatchPhases) throws -> AIBatchDraft {
            var draft = try AIBatchDraft.begin(first: first, last: last, source: preview.snapshot(first), rule: preview.rule(),
                connectionID: connection.id.uuidString, identity: connection.analysisIdentity, phases: phases, onePageEntry: first == last)
            draft.localPendingRunID = UUID().uuidString
            return draft
        }
        func run(_ draft: AIBatchDraft) async throws -> AIBatchDraft {
            try await AIBatchRunner.run(draft, load: { try preview.snapshot($0,run:draft.localPendingRunID) },
                rule: preview.rule, client: preview.client, context: 16_000, failureLog: preview.diagnostics,
                phaseAlreadySaved: { try preview.saved($0,mode:$1) }, checkpoint: {try preview.reviews.save($0)}) { _,_ in }
        }
        let first = try preview.snapshot(1), firstToken = try XCTUnwrap(first.authoredGeneration)
        XCTAssertFalse(try preview.saved(first, mode: .people))
        let single = try await run(begin(1,1,.peopleOnly))
        try preview.publish(single) // genuine zero returned by the mock
        let zero = try XCTUnwrap(db.objects(RealmManualDialogueAIPhaseReceipt.self).first)
        XCTAssertEqual(zero.phase, "people"); XCTAssertEqual(zero.personIDsJSON, "[]")
        XCTAssertTrue(try preview.saved(first, mode: .people))
        XCTAssertEqual(preview.client.completed, 1)

        preview.client.extractsSyntheticPerson = true
        preview.client.failBeforeRequest = 3 // after page 1 speakers and page 2 people
        do { _ = try await run(begin(1,2,.both)); XCTFail("expected fake quota failure") }
        catch { XCTAssertEqual(error as? AIAnalysisError, .quota) }
        let partial = try XCTUnwrap(preview.reviews.load(novel))
        XCTAssertEqual(partial.completedPages, 1)
        XCTAssertEqual(partial.pages.first?.source.authoredGeneration, firstToken)
        try preview.publish(partial)
        XCTAssertEqual(AIAnalysisRealmStore.pendingReviewChapters(realm: db, novel: novel), [1])
        XCTAssertFalse(try preview.saved(preview.snapshot(2), mode: .dialogue))
        let resumed = try await run(partial)
        XCTAssertEqual(resumed.completedPages, 2)
        try preview.publish(resumed)
        XCTAssertEqual(preview.client.completed, 4) // neither completed phase was sent again
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("aiReviewState = 'pending'").count, 2)
        let born = try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).first(where: { $0.name == "小梅" }))
        XCTAssertEqual(born.aiReviewState, "pending")
        let pending = try XCTUnwrap(db.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 2").first)
        let pendingID = pending.id
        XCTAssertTrue(ManualDialogueStore.includesAssignment(pending, realm: db))
        try db.write {
            try ManualDialogueStore.setDialogueRanges(realm: db, novelID: novel, chapter: 2, hash: pending.contentHash,
                ranges: [.init(location: pending.location, length: pending.length)], kind: "normal", personID: "", speakerID: "")
        }
        try preview.settle(2, accept: false)
        XCTAssertEqual(born.aiReviewState, "rejected")
        XCTAssertFalse(born.isInvalidated)
        XCTAssertEqual(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: pendingID)?.kind, "normal")
        XCTAssertEqual(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: handID)?.personID, handPerson)
        try preview.settle(1, accept: true)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1 AND aiReviewState = ''").count, 2)

        let page = AIReviewCloudBoundary.PageProof(novelID: novel, chapter: 1, contentHash: first.hash, ruleIdentity: try preview.rule())
        let old = Authority.Head(page: page, version: 1, token: firstToken)
        let authority = try Authority(realm: db, authorizedHead: old)
        var assets: [URL] = []
        defer { for url in assets { try? FileManager.default.removeItem(at: url) } }
        let b = try authority.saveIsolatedEditorBody(expected: old, content: "変化。「一」", subtitle: nil,
            requireEnrollment: true, beforeCommit: { assets.append($0) })
        let a2 = try authority.saveIsolatedEditorBody(expected: b, content: first.content, subtitle: nil,
            requireEnrollment: true, beforeCommit: { assets.append($0) })
        XCTAssertEqual(a2.page.contentHash, first.hash)
        XCTAssertThrowsError(try preview.publish(resumed)) // Same bytes, different generation.
        XCTAssertFalse(try preview.saved(preview.snapshot(1), mode: .people))
        XCTAssertNil(ManualDialogueSettings.load(realm: db, novelID: novel, cache: .init()).byPage[1])
        try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.pause(db, novel: novel, chapter: 1)
        XCTAssertThrowsError(try preview.snapshot(1))
        XCTAssertThrowsError(try preview.publish(single))
        XCTAssertTrue(try preview.diagnostics.load().allSatisfy { $0.response.isEmpty })
    }

    @MainActor func testOrdinaryOfflineBatchFixtureStagesIndependentPagesAndPreservesManual() async throws {
        guard #available(iOS 16, *) else{throw XCTSkip("requires the ordinary batch view")}
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        defer{try? FileManager.default.removeItem(at:folder)}
        let preview=try AIBatchOfflinePendingPreview(directory:folder)
        let editor=try preview.makeOrdinaryPreview()
        editor.loadViewIfNeeded()
        XCTAssertEqual(editor.navigationItem.rightBarButtonItems?.map(\.title),["Offline AI"])
        let view=preview.pageView(1)
        XCTAssertNotNil(view.offlineScope)
        XCTAssertTrue(view.reviews === preview.reviews)
        let ordinaryDefaults=AIBatchAnalysisView(novelID:preview.novelID,initialChapter:1,lastChapter:2,store:preview.store,
            chatGPT:view.chatGPT,compatible:view.compatible,load:view.load,rule:view.rule,apply:view.apply)
        XCTAssertNil(ordinaryDefaults.offlineScope)
        XCTAssertNotEqual(ordinaryDefaults.reviews.directory,view.reviews.directory)
        let initialHand=try XCTUnwrap(preview.realm.objects(RealmManualDialogueAssignment.self).first)
        let handID=initialHand.id,handSpeaker=initialHand.personID
        for chapter in [1,2] {
            let connection=try preview.store.record(preview.connection)
            var initial=try AIBatchDraft.begin(first:chapter,last:chapter,source:preview.snapshot(chapter),rule:preview.rule(),
                connectionID:connection.id.uuidString,identity:connection.analysisIdentity)
            initial.localPendingRunID=UUID().uuidString
            let done=try await AIBatchRunner.run(initial,load:{try preview.snapshot($0,run:initial.localPendingRunID)},
                rule:preview.rule,client:preview.client,context:16_000,failureLog:preview.diagnostics,
                phaseAlreadySaved:{try preview.saved($0,mode:$1)},checkpoint:{try preview.reviews.save($0)}){_,_ in}
            try preview.publish(done)
            let reopened=AIBatchReviewStore(directory:preview.reviews.directory)
            XCTAssertEqual(try reopened.load(preview.novelID)?.completedPages,1)
            XCTAssertEqual(FixedChapterDialogueAssignments.rows(preview.realm,novelID:preview.novelID)
                .filter{$0.aiReviewState=="pending"}.count,chapter)
            try preview.reviews.discard(preview.novelID)
        }
        XCTAssertEqual(preview.client.completed,4)
        try preview.settle(1,accept:true)
        try preview.settle(2,accept:false)
        XCTAssertEqual(FixedChapterDialogueAssignments.find(preview.realm,novelID:preview.novelID,chapter:1,id:handID)?.personID,handSpeaker)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(preview.realm,novelID:preview.novelID,chapter:1).filter{$0.aiReviewState.isEmpty}.count,2)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(preview.realm,novelID:preview.novelID,chapter:2,includeRejected:true)
            .filter{$0.aiReviewState=="rejected"}.count,1)
        XCTAssertTrue(try preview.diagnostics.load().isEmpty)
    }

    func testIsolatedLocalReviewCheckpointRoundTripsButDefersStaleAndManualConflicts() async throws {
        typealias Checkpoint=AIAnalysisRealmStore.IsolatedReviewCheckpoint
        let novel="synthetic-novel",rule=DialogueDetectionRule.japanese,body="次郎が登場。「一」普通。「手動」",other="地の文のみ"
        func fixture(firstText:String)throws->Realm {
            let db=try realm();try seed(db)
            try db.write {
                db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=rule.rawValue
                for (chapter,text) in [(17,firstText),(18,other),(19,body)] {
                    RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
                }
            }
            return db
        }
        let db=try fixture(firstText:body)
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
        let model=BatchModel();model.failDialogue=false
        for chapter in [17,19] {
            var draft=try AIBatchDraft.begin(first:chapter,last:chapter,source:load(chapter),rule:rule.rawValue,connectionID:UUID().uuidString,identity:"synthetic")
            draft.localPendingRunID=UUID().uuidString
            let done=try await AIBatchRunner.run(draft,load:load,rule:{rule.rawValue},client:model,context:32_000,checkpoint:{_ in}){_,_ in}
            try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:done)}
        }
        let zero=RealmManualDialogueAIPhaseReceipt()
        zero.novelID=novel;zero.runID=UUID().uuidString;zero.chapter=18;zero.contentHash=ManualDialogueDetector.hash(other)
        zero.ruleIdentity=rule.rawValue;zero.phase=AIAnalysisMode.people.rawValue;zero.disposition="confirmed"
        zero.id=AIAnalysisRealmStore.pendingPhaseID(novelID:novel,chapter:18,contentHash:zero.contentHash,rule:rule.rawValue,mode:.people)
        let range=try XCTUnwrap(ManualDialogueDetector.candidates(body,rule:rule).first?.range)
        try db.write {
            db.add(zero)
            try AIAnalysisRealmStore.settleLocalPending(realm:db,novelID:novel,chapters:[19],accept:false)
            AIAnalysisRealmStore.protectAutoRange(realm:db,novelID:novel,chapter:19,hash:ManualDialogueDetector.hash(body),range:range)
            let intent=RealmManualDialogueAIOutboundIntent();intent.id="secret-id";intent.namespace="private-account-scope"
            intent.payload=Data("never export".utf8);db.add(intent)
        }
        let archive=try Checkpoint.inventory(realm:db,novelID:novel)
        XCTAssertEqual(archive.version,1)
        let generated=try XCTUnwrap(archive.people.first{$0.avatarJSON != nil})
        let rawGenerated=try XCTUnwrap(generated.avatarJSON)
        XCTAssertNotNil(ManualDialogueAvatarStyle.decode(rawGenerated))
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:generated.id)?.avatarStyleJSON,rawGenerated)
        XCTAssertTrue(archive.receipts.contains{$0.id==zero.id && $0.people.isEmpty && $0.assignments.isEmpty})
        XCTAssertTrue(archive.receipts.flatMap(\.evidence).contains{$0.quote=="次郎が登場"})
        XCTAssertTrue(archive.assignments.contains{$0.state=="pending"})
        XCTAssertTrue(archive.assignments.contains{$0.state=="rejected"})
        XCTAssertEqual(archive.guards.count,1)
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".json")
        defer{try? FileManager.default.removeItem(at:url)}
        try Checkpoint.encode(archive).write(to:url,options:.atomic)
        let bytes=try Data(contentsOf:url),text=String(decoding:bytes,as:UTF8.self)
        for excluded in ["private-account-scope","never export","prompt","recommendation","speakerID","avatarStyle"] {
            XCTAssertFalse(text.contains(excluded))
        }
        let reopened=try Checkpoint.decode(bytes)
        XCTAssertEqual(reopened,archive)
        XCTAssertThrowsError(try Checkpoint.decode(Data(text.replacingOccurrences(of:"\"version\":1",with:"\"version\":99").utf8))) {
            XCTAssertEqual($0 as? Checkpoint.Failure,.unsupportedVersion)
        }
        let fresh=try fixture(firstText:body)
        XCTAssertTrue(try Checkpoint.plan(reopened,against:fresh).canPrepareRestore)
        XCTAssertTrue(fresh.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let pending=try XCTUnwrap(archive.assignments.first{$0.state=="pending"})
        let hand=RealmManualDialogueAssignment();hand.novelID=novel;hand.chapterNumber=pending.chapter
        hand.contentHash=pending.hash;hand.location=pending.location;hand.length=pending.length;hand.kind="normal"
        try fresh.write{fresh.add(hand)}
        XCTAssertTrue(try Checkpoint.plan(reopened,against:fresh).issues.contains(.manualConflict(pending.id)))
        XCTAssertEqual(hand.kind,"normal")
        let changed="別人が登場。「一」普通。「手動」"
        let stale=try fixture(firstText:changed)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm:stale,novelID:novel,chapter:17)?.content,changed)
        XCTAssertTrue(try Checkpoint.plan(reopened,against:stale).issues.contains(.staleChapter(17)))
        XCTAssertTrue(fresh.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let target=try fixture(firstText:body)
        let ordinary=try XCTUnwrap(target.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a"))
        try target.write{ordinary.name="手動の人";ordinary.speakerID="hand-voice"}
        let approved=try Checkpoint.plan(reopened,against:target)
        XCTAssertTrue(approved.canPrepareRestore,"\(approved.issues)")
        XCTAssertThrowsError(try Checkpoint.restore(reopened,approved:approved,into:fresh))
        enum Interrupted:Error {case beforeCommit}
        XCTAssertThrowsError(try Checkpoint.restore(reopened,approved:approved,into:target){throw Interrupted.beforeCommit})
        XCTAssertTrue(target.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        XCTAssertTrue(target.objects(RealmManualDialogueAssignment.self).isEmpty)
        let inserted=try Checkpoint.restore(reopened,approved:approved,into:target)
        XCTAssertEqual(inserted,reopened.receipts.count+reopened.assignments.count+reopened.people.count+reopened.guards.count)
        XCTAssertEqual(try Checkpoint.inventory(realm:target,novelID:novel),reopened)
        XCTAssertEqual(target.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:generated.id)?.avatarStyleJSON,rawGenerated)
        XCTAssertEqual(try Checkpoint.restore(reopened,approved:approved,into:target),0)
        XCTAssertEqual(ordinary.name,"手動の人");XCTAssertEqual(ordinary.speakerID,"hand-voice")
        XCTAssertEqual(target.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:zero.id)?.disposition,"confirmed")
        XCTAssertTrue(target.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        let changedTarget=try fixture(firstText:body)
        let onceApproved=try Checkpoint.plan(reopened,against:changedTarget)
        let late=RealmManualDialogueAssignment();late.novelID=novel;late.chapterNumber=pending.chapter
        late.contentHash=pending.hash;late.location=pending.location;late.length=pending.length
        try changedTarget.write{changedTarget.add(late)}
        XCTAssertThrowsError(try Checkpoint.restore(reopened,approved:onceApproved,into:changedTarget)){
            XCTAssertEqual($0 as? Checkpoint.Failure,.unapprovedOrChangedPlan)
        }
        XCTAssertEqual(changedTarget.objects(RealmManualDialogueAssignment.self).map(\.id),[late.id])
        let pendingPerson=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).first{$0.aiReviewState=="pending"})
        let system=RealmSpeakerSetting();system.name="fixture-portable-system";system.type="AVSpeechSynthesizer"
        system.voiceIdentifier="synthetic-system-id";system.rate=0.5
        try db.write{db.add(system);pendingPerson.speakerID=system.name}
        let withVoice=try Checkpoint.inventory(realm:db,novelID:novel)
        let voiceTarget=try fixture(firstText:body)
        XCTAssertTrue(try Checkpoint.plan(withVoice,against:voiceTarget).issues.contains(.voiceUnavailable(system.name)))
        let identical=RealmSpeakerSetting(value:system)
        try voiceTarget.write{identical.rate=0.7;voiceTarget.add(identical)}
        XCTAssertTrue(try Checkpoint.plan(withVoice,against:voiceTarget).issues.contains(.voiceUnavailable(system.name)))
        try voiceTarget.write{identical.rate=system.rate}
        let portable=try Checkpoint.plan(withVoice,against:voiceTarget)
        XCTAssertTrue(portable.canPrepareRestore,"\(portable.issues)")
        try Checkpoint.restore(withVoice,approved:portable,into:voiceTarget)
        XCTAssertEqual(voiceTarget.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:pendingPerson.id)?.speakerID,system.name)

        var userAvatar=try XCTUnwrap(ManualDialogueAvatarStyle.decode(rawGenerated))
        userAvatar.userImageID=UUID()
        try db.write{pendingPerson.avatarStyleJSON=String(decoding:try JSONEncoder().encode(userAvatar),as:UTF8.self)}
        let withUserImage=try Checkpoint.inventory(realm:db,novelID:novel)
        XCTAssertTrue(try Checkpoint.plan(withUserImage,against:voiceTarget).issues.contains(.avatarUnavailable(pendingPerson.id)))
        try db.write{pendingPerson.speakerID="unportable-voice"}
        let omitted=try Checkpoint.inventory(realm:db,novelID:novel)
        XCTAssertFalse(String(decoding:try Checkpoint.encode(omitted),as:UTF8.self).contains("unportable-voice"))
        let omission=try Checkpoint.plan(omitted,against:try fixture(firstText:body))
        XCTAssertTrue(omission.issues.contains(.withheldReviewValues))
    }

    func testLocalPendingRealRowsAcrossPagesCanRejectThenAcceptOrAcceptThenReject() async throws {
        for rejectFirst in [false,true] {
            let db=try realm();try seed(db)
            let novel="synthetic-novel",rule=DialogueDetectionRule.japanese.rawValue
            try db.write {
                db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=rule
                for (chapter,body) in [(17,"次郎が登場。「一」"),(18,"次郎は続けた。「二」")] {
                    RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
                }
            }
            let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
            let model=BatchModel();model.failDialogue=false
            let initial=try AIBatchDraft.begin(first:17,last:18,source:load(17),rule:rule,connectionID:UUID().uuidString,identity:"synthetic")
            let complete=try await AIBatchRunner.run(initial,load:load,rule:{rule},client:model,context:32_000,checkpoint:{_ in}){_,_ in}
            XCTAssertTrue(complete.complete);XCTAssertEqual(model.requests.count,4)
            try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:complete)}
            try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:complete)}
            let person=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).filter("name = %@", "次郎").first)
            XCTAssertEqual(person.aiReviewState,AIAnalysisRealmStore.pendingState)
            func rows()->[RealmManualDialogueAssignment] {
                FixedChapterDialogueAssignments.rows(db,novelID:novel,includeRejected:true).filter{$0.personID==person.id}
            }
            XCTAssertEqual(rows().count,2)
            XCTAssertEqual(rows().first?.aiReviewState,AIAnalysisRealmStore.pendingState)
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,0)
            XCTAssertTrue(AIAnalysisRealmStore.hasPendingPhase(realm:db,snapshot:try load(18),rule:rule,mode:.people))
            let export=try ManualDialogueStore.export(realm:db)
            XCTAssertTrue((export["assignments"] as? [[String:Any]])?.isEmpty == true)
            XCTAssertThrowsError(try ManualDialogueStore.requireNoLocalAIReviewBeforeCopy(db))
            XCTAssertNil(person.record["aiReviewState"])
            XCTAssertEqual(try FixedChapterDialogueAssignments.read(db,novelID:novel,chapter:17)?.entries.first?.reviewState,"pending")
            let skip:(AIAnalysisSnapshot,AIAnalysisMode)throws->Bool={source,mode in
                AIAnalysisRealmStore.hasPendingPhase(realm:db,snapshot:source,rule:rule,mode:mode)
            }
            let next=try AIBatchDraft.begin(first:17,last:18,source:load(17),rule:rule,connectionID:UUID().uuidString,identity:"synthetic")
            XCTAssertEqual(try next.phasePlan(rule:rule,load:load,phaseAlreadySaved:skip).saved.count,4)
            let repeated=try await AIBatchRunner.run(next,load:load,rule:{rule},client:model,context:32_000,phaseAlreadySaved:skip,checkpoint:{_ in}){_,_ in}
            XCTAssertTrue(repeated.complete);XCTAssertEqual(model.requests.count,4)

            // Old app receipts may open the new additive string field blank.
            try db.write{db.objects(RealmManualDialogueAIPhaseReceipt.self).forEach{$0.projectedAssignmentOwnersJSON=""}}
            func settle(_ chapter:Int,_ accept:Bool)throws {
                try db.write{try AIAnalysisRealmStore.settleLocalPending(realm:db,novelID:novel,chapters:[chapter],accept:accept)}
            }
            if rejectFirst {try settle(17,false);XCTAssertEqual(person.aiReviewState,"pending");try settle(18,true)}
            else {try settle(18,true);try settle(17,false)}
            XCTAssertEqual(person.aiReviewState,"")
            XCTAssertEqual(rows().first{$0.chapterNumber==17}?.aiReviewState,"rejected")
            XCTAssertEqual(rows().first{$0.chapterNumber==18}?.aiReviewState,"")
            XCTAssertFalse(AIAnalysisRealmStore.hasPendingPhase(realm:db,snapshot:try load(17),rule:rule,mode:.people))
            XCTAssertTrue(AIAnalysisRealmStore.hasPendingPhase(realm:db,snapshot:try load(18),rule:rule,mode:.people))
        }
    }

    func testInterruptedLocalPendingJobKeepsPublishedPageAndResumesWithoutResendingIt() async throws {
        let db=try realm();try seed(db)
        let novel="synthetic-novel",rule=DialogueDetectionRule.japanese.rawValue
        try db.write {
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=rule
            let voice=RealmSpeakerSetting();voice.name="fixture-voice";voice.type="AVSpeechSynthesizer";db.add(voice)
            for (chapter,body) in [(17,"次郎が登場。「一」"),(18,"次郎は続けた。「二」")] {
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
            }
        }
        let runID=UUID().uuidString
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0,excludingPendingRunID:runID)}
        var initial=try AIBatchDraft.begin(first:17,last:18,source:load(17),rule:rule,connectionID:UUID().uuidString,identity:"synthetic")
        initial.localPendingRunID=runID
        let model=BatchModel()
        var checkpoint=initial
        func save(_ incoming:AIBatchDraft)throws {
            var value=incoming
            if let new=value.newPeople.first {value.personVoices=[new.id:"fixture-voice"]}
            checkpoint=value
            if value.completedPages>0 {try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:value)}}
        }
        do {
            _=try await AIBatchRunner.run(initial,load:load,rule:{rule},client:model,context:32_000,checkpoint:save){_,_ in}
            XCTFail("Expected mocked interruption")
        }catch{XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        XCTAssertEqual(checkpoint.completedPages,1)
        XCTAssertTrue(try load(17).people.allSatisfy{$0.name != "次郎"})
        let normal=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:17)
        XCTAssertTrue(normal.people.contains{$0.name=="次郎"})
        XCTAssertEqual(normal.protectedRanges.count,1)
        let prepared=ManualDialogueSettings.load(realm:db,novelID:novel,cache:StoryTextClassifier.SpeakerSettingCache(),page:17)
        XCTAssertEqual(prepared.byPage[17]?.count,1)
        try db.write{
            let manuallyConfirmed=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).filter("name = %@", "次郎").first)
            manuallyConfirmed.aiReviewState=""
        }
        let rebased=try XCTUnwrap(checkpoint.rebasedReview(rule:rule,load:load))
        XCTAssertEqual(rebased.inferenceDictionary.filter{$0.name=="次郎"}.count,1)
        let completed=try await AIBatchRunner.run(rebased,load:load,rule:{rule},client:model,context:32_000,checkpoint:save){_,_ in}
        XCTAssertTrue(completed.complete)
        XCTAssertEqual(model.requests.filter{$0.contains("次郎が登場")}.count,2)
        XCTAssertEqual(model.requests.filter{$0.contains("次郎は続けた")}.count,3)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).filter{$0.aiReviewState=="pending"}.count,2)
    }

    func testLocalReceiptVoiceOnlyRequiresExplicitAdoptionAndKeepsLateValidVoice()throws {
        let db=try realm();try seed(db)
        let novel="synthetic-novel",rule=DialogueDetectionRule.japanese.rawValue
        try db.write {
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=rule
            for (id,allowed) in [("recommended",true),("human",false)] {
                let row=RealmSpeakerSetting();row.name=id;row.type="AVSpeechSynthesizer";row.aiVoiceFeatures="synthetic"
                row.aiVoiceBinding=SpeakerAIProfile.binding(row);row.aiVoiceCandidate=allowed;db.add(row)
            }
        }
        let current=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1,includeVoiceOnly:true)
        let candidate=try XCTUnwrap(current.voiceCandidates.first{$0.speakerID=="recommended"})
        var draft=try AIBatchDraft.begin(first:1,last:1,source:current,rule:rule,connectionID:UUID().uuidString,identity:"mock",phases:.peopleOnly,onePageEntry:true)
        draft.localPendingRunID=UUID().uuidString
        draft.pages[0].newPeople=[];draft.pages[0].extractionVoices=[candidate]
        draft.pages[0].existingDetections=[.init(personID:"p-b",name:"太郎",evidence:"太郎は答えた",recommendation:candidate,reason:"合成のみ")]
        try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:draft)}
        let person=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b"))
        let detail=try XCTUnwrap(AIAnalysisRealmStore.localEvidence(realm:db,novelID:novel).first)
        XCTAssertTrue(detail.canAdoptVoice);XCTAssertEqual(person.speakerID,"")
        try db.write {person.speakerID="human"}
        try db.write {XCTAssertFalse(try AIAnalysisRealmStore.adoptLocalVoice(realm:db,novelID:novel,receiptID:detail.receiptID,personID:person.id))}
        XCTAssertEqual(person.speakerID,"human")
        try db.write {person.speakerID="deleted-or-missing"}
        try db.write {XCTAssertTrue(try AIAnalysisRealmStore.adoptLocalVoice(realm:db,novelID:novel,receiptID:detail.receiptID,personID:person.id))}
        XCTAssertEqual(person.speakerID,"recommended");XCTAssertEqual(person.aiReviewState,"")
    }

    func testSeparatePendingJobsReuseFirstPageCastAndEvidence() async throws {
        let db=try realm();try seed(db)
        let novel="synthetic-novel",rule=DialogueDetectionRule.japanese.rawValue
        try db.write {
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=rule
            for (chapter,body) in [(17,"😀次郎が登場。「同じ」"),(18,"別の場面。次郎が登場。「同じ」")] {
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
            }
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
        let model=BatchModel();model.failDialogue=false
        for chapter in [17,18] {
            var initial=try AIBatchDraft.begin(first:chapter,last:chapter,source:load(chapter),rule:rule,connectionID:UUID().uuidString,identity:"synthetic")
            initial.localPendingRunID=UUID().uuidString
            let complete=try await AIBatchRunner.run(initial,load:load,rule:{rule},client:model,context:32_000,checkpoint:{_ in}){_,_ in}
            try db.write{try AIAnalysisRealmStore.materializeLocalPending(realm:db,draft:complete)}
        }
        XCTAssertEqual(model.requests.count,4)
        XCTAssertEqual(Set(model.speakerIDs).count,1)
        let evidence=AIAnalysisRealmStore.localEvidence(realm:db,novelID:novel)
        XCTAssertEqual(evidence.map(\.chapter),[17,18])
        XCTAssertEqual(evidence.map{ $0.detection.evidence },["次郎が登場","次郎が登場"])
        XCTAssertEqual(Set(evidence.map{ $0.detection.personID }).count,1)
        XCTAssertEqual(Set(evidence.map(\.receiptID)).count,2)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).filter{$0.aiReviewState=="pending"}.count,2)
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
    }

    func testSpeakerOnlyWithEmptyCastNeverSendsOrCheckpoints() async throws {
        final class Model:AITextCompleting {
            var calls=0
            func complete(_ prompt:AIAnalysisPrompt) async throws -> String {calls += 1;throw AIAnalysisError.invalidResult}
        }
        let source=try snapshot()
        let empty=try AIAnalysisSnapshot(novelID:source.novelID,chapter:source.chapter,content:source.content,people:[],ranges:source.quotes.map(\.range),protectedRanges:[])
        let draft=try AIBatchDraft.begin(first:empty.chapter,last:empty.chapter,source:empty,rule:"rule",connectionID:UUID().uuidString,identity:"fixture",phases:.dialogueOnly)
        let client=Model()
        do{
            _ = try await AIBatchRunner.run(draft,load:{_ in empty},rule:{"rule"},client:client,context:8192,checkpoint:{_ in XCTFail("No checkpoint expected")},progress:{_,_ in XCTFail("No progress expected")})
            XCTFail("Expected zero eligible characters")
        }catch{XCTAssertEqual(error as? AIAnalysisError,.dialogueOnlyNoCharacters)}
        XCTAssertEqual(client.calls,0)
        let populated=try AIBatchDraft.begin(first:source.chapter,last:source.chapter,source:source,rule:"rule",connectionID:UUID().uuidString,identity:"fixture",phases:.dialogueOnly)
        XCTAssertNoThrow(try populated.validateSpeakerOnlyCast())
        for mode in [AIBatchPhases.both,.peopleOnly] {
            let allowed=try AIBatchDraft.begin(first:empty.chapter,last:empty.chapter,source:empty,rule:"rule",connectionID:UUID().uuidString,identity:"fixture",phases:mode)
            XCTAssertNoThrow(try allowed.validateSpeakerOnlyCast())
        }
    }

    func testBatchPhaseSelectionPersistsAndDoesNotSendSkippedPhases()async throws {
        final class Model:AITextCompleting {
            var calls:[AIAnalysisMode]=[],failAt=2
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                let input=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let targets=input["targets"] as? [[String:String]]
                calls.append(targets==nil ? .people:.dialogue)
                if calls.count==failAt{throw AIAnalysisError.quota}
                let answer:[String:Any]=targets.map{["assignments":$0.map{["quote_id":$0["quote_id"]!,"person_id":"p-a"]}]} ?? ["people":[]]
                return String(decoding:try JSONSerialization.data(withJSONObject:answer),as:UTF8.self)
            }
        }
        let initial=try snapshot()
        let load:(Int)throws->AIAnalysisSnapshot={chapter in try .init(novelID:initial.novelID,chapter:chapter,content:initial.content,people:initial.people,ranges:initial.quotes.map(\.range),protectedRanges:[])}
        for phases in AIBatchPhases.allCases {
            let model=Model(),connection=UUID().uuidString
            var draft=try AIBatchDraft.begin(first:1,last:2,source:initial,rule:"rule",connectionID:connection,identity:"model",phases:phases)
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer{try? FileManager.default.removeItem(at:folder)}
            let store=AIBatchReviewStore(directory:folder)
            do{
                _ = try await AIBatchRunner.run(draft,load:load,rule:{"rule"},client:model,context:8192,checkpoint:{try store.save($0)}){_,_ in}
                XCTFail("expected quota")
            }catch{XCTAssertEqual(error as? AIAnalysisError,.quota)}
            draft=try XCTUnwrap(store.load(initial.novelID));XCTAssertEqual(draft.phases,phases)
            XCTAssertEqual(draft.completedPages,phases == .both ? 0:1)
            XCTAssertEqual(draft.nextStage,phases == .peopleOnly ? .people:.dialogue)
            let result=try await AIBatchRunner.run(draft,load:load,rule:{"rule"},client:model,context:8192,checkpoint:{try store.save($0)}){_,_ in}
            XCTAssertTrue(result.complete);XCTAssertEqual(result.completedPages,2)
            XCTAssertEqual(model.calls,phases == .both ? [.people,.dialogue,.dialogue,.people,.dialogue]:phases == .peopleOnly ? [.people,.people,.people]:[.dialogue,.dialogue,.dialogue])
            XCTAssertEqual(result.pages.allSatisfy{$0.dialogue != nil},phases.infersSpeakers)
            if phases != .both {
                XCTAssertThrowsError(try AIBatchDraft.begin(first:1,last:2,source:initial,rule:"rule",connectionID:connection,identity:"model",automatic:true,phases:phases))
            }
        }
    }
    func testBatchPrefixAdoptionReceiptAndFreshContinuation()async throws {
        let db=try realm();try seed(db);let novel="synthetic-novel"
        try db.write{
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (i,body) in ["次郎が登場して「一」","次郎は続けた「二」"].enumerated() {
                RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:i+1,downloadDate:Date()))
            }
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
        let rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIBatchReviewStore(directory:dir),model=BatchModel()
        let initial=try AIBatchDraft.begin(first:1,last:2,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"m")
        do{_ = try await AIBatchRunner.run(initial,load:load,rule:rule,client:model,context:8192,checkpoint:{try store.save($0)}){_,_ in};XCTFail("expected interrupted second page")}
        catch {XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        var saved=try XCTUnwrap(store.load(novel));XCTAssertEqual(saved.completedPages,1);XCTAssertEqual(saved.nextPage,2)
        var cross=saved
        let unfinished=AIBatchPerson(id:UUID().uuidString,name:"二",evidence:"「二」")
        cross.pages[1].newPeople=[unfinished]
        let firstQuote=try XCTUnwrap(cross.pages[0].source.quotes.first)
        try cross.revise(chapter:1,quotes:[firstQuote.id],personID:unfinished.id)
        XCTAssertThrowsError(try cross.completedPrefix()){XCTAssertEqual($0 as? AIAnalysisError,.batchUnfinishedReference)}
        try cross.revise(chapter:1,quotes:[firstQuote.id],personID:nil)
        XCTAssertEqual(try cross.completedPrefix().rejectedQuotes,[firstQuote.id])
        saved.reviewAdoptionID=UUID().uuidString;try store.save(saved)
        let committed:(AIBatchDraft)->Bool={AIAnalysisRealmStore.hasAdoptedCompletedPages(realm:db,draft:$0)}
        XCTAssertFalse(committed(saved))
        try db.write{let applied=try AIAnalysisRealmStore.adoptCompletedPages(realm:db,draft:saved);XCTAssertEqual(applied.newPeople,1);XCTAssertEqual(applied.assignments,1)}
        // Simulate stopping immediately after the transaction, before JSON rollover.
        let disk=try XCTUnwrap(AIBatchReviewStore(directory:dir).load(novel));XCTAssertTrue(committed(disk))
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.adoptCompletedPages(realm:db,draft:disk).unchanged,1)}
        let resumed=try XCTUnwrap(AIBatchReviewAdoption.recover(disk,store:store,rule:rule,load:load,committed:committed))
        XCTAssertEqual(resumed.first,2);XCTAssertNil(resumed.reviewAdoptionID);XCTAssertTrue(resumed.basePeople.contains{$0.name=="次郎"})
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).count,1)
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
        let before=model.requests.count
        let final=try await AIBatchRunner.run(resumed,load:load,rule:rule,client:model,context:8192,checkpoint:{try store.save($0)}){_,_ in}
        XCTAssertTrue(final.complete)
        XCTAssertTrue(model.requests.dropFirst(before).allSatisfy{$0.contains("次郎は続けた")})
    }
    func testOnePageSharedPhasesPreservePriorResultsAndVoiceOnlyAdoption()async throws {
        final class Model:AITextCompleting {
            var calls:[AIAnalysisMode]=[]
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                let payload=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let result:[String:Any]
                if let targets=payload["targets"] as? [[String:String]] {
                    calls.append(.dialogue)
                    result=["assignments":targets.map{["quote_id":$0["quote_id"]!,"person_id":"p-a"]}]
                }else{
                    calls.append(.people)
                    XCTAssertEqual(payload["voice_only_person_ids"] as? [String],["p-b"])
                    let id=try XCTUnwrap((payload["voice_candidates"] as? [[String:String]])?.first?["candidate_id"])
                    result=["people":[["candidate_id":"x","name":"太郎","evidence":"太郎は答えた","voice_candidate_id":id,"voice_reason":"synthetic"]]]
                }
                return String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
            }
        }
        for initial in [AIBatchPhases.peopleOnly,.dialogueOnly] {
            let db=try realm();try seed(db);let novel="synthetic-novel"
            let preset=RealmSpeakerSetting();preset.name="fixed-voice";preset.type="AVSpeechSynthesizer";preset.aiVoiceFeatures="calm";preset.aiVoiceBinding=SpeakerAIProfile.binding(preset);preset.aiVoiceCandidate=true
            try db.write{db.add(preset);db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue}
            let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0,includeVoiceOnly:true)}
            let rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
            let model=Model()
            let original=try AIBatchDraft.begin(first:1,last:1,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"fixture",phases:initial,onePageEntry:true)
            let first=try await AIBatchRunner.run(original,load:load,rule:rule,client:model,context:8192,checkpoint:{_ in}){_,_ in}
            XCTAssertEqual(model.calls,[initial.firstMode]);XCTAssertTrue(first.complete)
            let secondMode:AIAnalysisMode=initial == .peopleOnly ? .dialogue:.people
            let combined=try first.addingOnePagePhase(secondMode)
            XCTAssertTrue(combined.isReviewable(combined.pages[0]))
            XCTAssertEqual(try combined.phasePlan(rule:rule(),load:load).remaining,[.init(chapter:1,mode:secondMode)])
            var final=try await AIBatchRunner.run(combined,load:load,rule:rule,client:model,context:8192,checkpoint:{_ in}){_,_ in}
            XCTAssertEqual(model.calls,[initial.firstMode,secondMode])
            XCTAssertTrue(final.newPeople.isEmpty);XCTAssertEqual(final.existingDetections.map(\.name),["太郎"])
            XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")?.speakerID,"")
            final.acceptedExistingVoices=["p-b"]
            if initial == .dialogueOnly {
                try db.write{
                    let manual=RealmSpeakerSetting();manual.name="manual-before-adopt";manual.type="AVSpeechSynthesizer";db.add(manual)
                    db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")?.speakerID=manual.name
                }
            }
            try db.write{
                let applied=try AIAnalysisRealmStore.applyBatch(realm:db,draft:final)
                XCTAssertEqual(applied.voices,initial == .peopleOnly ? 1:0)
            }
            XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")?.speakerID,initial == .peopleOnly ? "fixed-voice":"manual-before-adopt")
        }
    }
    func testCurrentBatchExpansionSkipsSavedSixteenAndEmptySeventeenExtraction()async throws {
        final class Model:AITextCompleting {
            var calls:[String]=[]
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                let input=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let body=try XCTUnwrap(input["page_text"] as? String)
                let targets=input["targets"] as? [[String:String]]
                calls.append(body+":"+(targets == nil ? "people":"dialogue"))
                if let targets{return String(decoding:try JSONSerialization.data(withJSONObject:["assignments":targets.map{["quote_id":$0["quote_id"]!,"person_id":"p-a"]}]),as:UTF8.self)}
                return "{\"people\":[]}"
            }
        }
        let load:(Int)throws->AIAnalysisSnapshot={chapter in
            let body="人工\(chapter)。「台詞」"
            return try .init(novelID:"synthetic",chapter:chapter,content:body,people:self.people,ranges:ManualDialogueDetector.candidates(body).map(\.range),protectedRanges:[])
        }
        var draft=try AIBatchDraft.begin(first:16,last:17,source:load(16),rule:"rule",connectionID:UUID().uuidString,identity:"fixture")
        draft.pages[0].newPeople=[]
        draft.pages[0].dialogue = .init(quotes:draft.pages[0].source.quotes.map{.init(id:$0.id,personID:"p-a")})
        draft.pages.append(.init(source:try AIBatchDraft.source(load(17)),newPeople:[]))
        let extended=try draft.extending(to:18)
        let plan=try extended.phasePlan(rule:"rule",load:load)
        XCTAssertEqual(plan.saved,[.init(chapter:16,mode:.people),.init(chapter:16,mode:.dialogue),.init(chapter:17,mode:.people)])
        XCTAssertEqual(plan.remaining,[.init(chapter:17,mode:.dialogue),.init(chapter:18,mode:.people),.init(chapter:18,mode:.dialogue)])
        XCTAssertThrowsError(try extended.phasePlan(rule:"other",load:load))
        let model=Model()
        let complete=try await AIBatchRunner.run(extended,load:load,rule:{"rule"},client:model,context:8192,checkpoint:{_ in}){_,_ in}
        XCTAssertEqual(model.calls,["人工17。「台詞」:dialogue","人工18。「台詞」:people","人工18。「台詞」:dialogue"])
        XCTAssertEqual(try complete.phasePlan(rule:"rule",load:load).remaining.count,0)
        let rerun=try await AIBatchRunner.run(complete,load:load,rule:{"rule"},client:model,context:8192,checkpoint:{_ in}){_,_ in}
        XCTAssertEqual(rerun.completedPages,3);XCTAssertEqual(model.calls.count,3)
    }
    func testBatchCheckpointResumeAndAtomicApply()async throws {
        let db=try realm();try seed(db)
        let novel="synthetic-novel",bodies=["次郎が登場。「一」","次郎は続けた。「二」「手動」","次郎は答えた。「三」"]
        try db.write {
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (index,body) in bodies.enumerated(){RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:index+1,downloadDate:Date()))}
            let a=RealmManualDialogueAssignment();a.novelID=novel;a.chapterNumber=2;a.contentHash=ManualDialogueDetector.hash(bodies[1]);let range=ManualDialogueDetector.candidates(bodies[1]).last!.range;a.location=range.location;a.length=range.length;a.kind="person";a.personID="p-a";db.add(a)
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
        let rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIBatchReviewStore(directory:dir),client=BatchModel()
        let initial=try AIBatchDraft.begin(first:1,last:3,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"synthetic")
        try store.save(initial)
        do{_ = try await AIBatchRunner.run(initial,load:load,rule:rule,client:client,context:32000,checkpoint:{try store.save($0)},progress:{_,_ in});XCTFail("Expected failure") }catch{XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        let partial=try XCTUnwrap(store.load(novel));XCTAssertEqual(partial.pages.count,2);XCTAssertEqual(partial.completedPages,1);XCTAssertNotNil(partial.pages[1].newPeople);XCTAssertNil(partial.pages[1].dialogue);XCTAssertEqual(partial.newPeople.count,1);XCTAssertEqual(client.requests.count,4)
        let id=try XCTUnwrap(partial.newPeople.first?.id);XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id))
        let finished=try await AIBatchRunner.run(partial,load:load,rule:rule,client:client,context:32000,checkpoint:{try store.save($0)},progress:{_,_ in})
        XCTAssertEqual(finished.completedPages,3);XCTAssertEqual(client.requests.count,7);XCTAssertEqual(Set(client.speakerIDs),[id]);XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        var rejected=finished;rejected.rejectedPeople.insert(id);XCTAssertEqual(rejected.pages.flatMap{$0.dialogue?.quotes ?? []}.filter{rejected.mayApply($0)}.count,0)
        try db.write{let result=try AIAnalysisRealmStore.applyBatch(realm:db,draft:rejected);XCTAssertEqual(result.newPeople,0);XCTAssertEqual(result.assignments,0)}
        XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id));XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        let manualPerson=RealmManualDialoguePerson();manualPerson.id="manual-later";manualPerson.novelID=novel;manualPerson.name="手動追加"
        let added=RealmManualDialogueAssignment();added.novelID=novel;added.chapterNumber=3;added.contentHash=ManualDialogueDetector.hash(bodies[2]);let range=ManualDialogueDetector.candidates(bodies[2]).first!.range;added.location=range.location;added.length=range.length;added.kind="normal"
        try db.write{
            db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.name="変更"
            db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.speakerID="manual-voice"
            db.add(added);db.add(manualPerson)
        }
        var rebased=try XCTUnwrap(try finished.rebasedReview(rule:rule(),load:load))
        XCTAssertEqual(rebased.completedPages,3)
        XCTAssertEqual(rebased.basePeople.first{$0.id=="p-a"}?.name,"変更")
        XCTAssertTrue(rebased.basePeople.contains{$0.id==manualPerson.id})
        XCTAssertNil(rebased.pages[2].dialogue?.quotes.first?.personID)
        XCTAssertThrowsError(try rebased.editDraftPerson(id,name:"次郎改",aliases:["変更"]))
        try rebased.editDraftPerson(id,name:"次郎改",aliases:["次郎","手紙の送り主"])
        XCTAssertEqual(rebased.draftReferenceCount(id),2)
        var held=rebased
        let secondQuote=try XCTUnwrap(held.pages[1].source.quotes.first)
        try held.revise(chapter:2,quotes:[secondQuote.id],personID:"p-a")
        XCTAssertEqual(held.draftReferenceCount(id),1)
        held.rejectedPeople.insert(id)
        XCTAssertEqual(held.draftReferenceCount(id),0)
        held.rejectedPeople.remove(id)
        XCTAssertEqual(held.draftReferenceCount(id),1)
        XCTAssertEqual(rebased.newPeople.first?.name,"次郎")
        XCTAssertEqual(rebased.newPeople.first?.evidence,"次郎が登場")
        XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id))
        try db.write{let summary=try AIAnalysisRealmStore.applyBatch(realm:db,draft:rebased);XCTAssertEqual(summary.newPeople,1);XCTAssertEqual(summary.assignments,2)}
        let committed=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id))
        XCTAssertEqual(committed.name,"次郎改")
        XCTAssertEqual(try CharacterAliases.decode(committed.aliasesJSON,canonical:committed.name),["次郎","手紙の送り主"])
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.speakerID,"manual-voice")
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).filter{$0.personID=="p-a"}.count,1)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).filter{$0.personID==id}.count,2)
        XCTAssertEqual(added.kind,"normal")
    }
    func testBatchAutoPageReceiptsUndoAndResume()async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true);defer{try? FileManager.default.removeItem(at:dir)}
        let config=Realm.Configuration(fileURL:dir.appendingPathComponent("synthetic.realm"),schemaVersion:RealmUtil.currentSchemaVersion)
        let db=try Realm(configuration:config);try seed(db);let novel="synthetic-novel",bodies=["次郎が登場。「一」「二」「三」","次郎は続けた。「四」「五」","次郎は答えた。「六」"]
        try db.write {
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (i,body) in bodies.enumerated(){RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:i+1,downloadDate:Date()))}
            let range=ManualDialogueDetector.candidates(bodies[1]).last!.range;AIAnalysisRealmStore.protectAutoRange(realm:db,novelID:novel,chapter:2,hash:ManualDialogueDetector.hash(bodies[1]),range:range)
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)},rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        var initial=try AIBatchDraft.begin(first:1,last:3,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"synthetic");initial.autoRunID=UUID().uuidString
        let store=AIBatchReviewStore(directory:dir.appendingPathComponent("draft")),model=BatchModel()
        try db.write{try AIAnalysisRealmStore.beginAutoRun(realm:db,draft:initial)};try store.save(initial)
        func checkpoint(_ value:AIBatchDraft)throws {try store.save(value);for page in value.pages where page.dialogue != nil{try db.write{_ = try AIAnalysisRealmStore.applyAutoPage(realm:db,draft:value,page:page)}}}
        do{_ = try await AIBatchRunner.run(initial,load:load,rule:rule,client:model,context:32000,checkpoint:checkpoint,progress:{_,_ in});XCTFail("expected failure")}catch{XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        let partial=try XCTUnwrap(store.load(novel));XCTAssertEqual(partial.completedPages,1);XCTAssertEqual(try AIAnalysisRealmStore.autoStatus(realm:db,draft:partial).0,1)
        let person=try XCTUnwrap(partial.newPeople.first?.id)
        func rows(_ page:Int?=nil)->[RealmManualDialogueAssignment] { FixedChapterDialogueAssignments.rows(db,novelID:novel,chapter:page) }
        let first=rows(1).sorted{$0.location<$1.location}
        XCTAssertEqual(first.count,3)
        let undoID=try XCTUnwrap(first.last?.id)
        try db.write{
            for (a,newPerson) in [(first[0],person),(first[1],"p-b")] {
                try ManualDialogueStore.setDialogueRanges(realm:db,novelID:novel,chapter:1,hash:a.contentHash,
                    ranges:[NSRange(location:a.location,length:a.length)],kind:"person",personID:newPerson,speakerID:"")
            }
        }
        let manualIDs=Set(rows(1).filter{$0.id != undoID}.map(\.id))
        XCTAssertEqual(manualIDs.count,2)
        XCTAssertTrue(manualIDs.isDisjoint(with:Set(first.map(\.id))))
        let reopened=try Realm(configuration:config);XCTAssertEqual(try AIAnalysisRealmStore.autoStatus(realm:reopened,draft:partial).0,1)
        let complete=try await AIBatchRunner.run(partial,load:load,rule:rule,client:model,context:32000,checkpoint:checkpoint,progress:{_,_ in})
        XCTAssertEqual(model.requests.count,7);XCTAssertEqual(try AIAnalysisRealmStore.autoStatus(realm:db,draft:complete).0,3);XCTAssertEqual(rows().count,5)
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.undoAutoRun(realm:db,draft:complete),3)}
        XCTAssertEqual(Set(rows().map(\.id)),manualIDs)
        XCTAssertEqual(rows(1).sorted{$0.location<$1.location}.map(\.personID),[person,"p-b"])
        XCTAssertNotNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person))
        XCTAssertTrue(try AIAnalysisRealmStore.autoStatus(realm:reopened,draft:complete).1);XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyAutoPage(realm:db,draft:complete,page:complete.pages[0])})
        var second=try AIBatchDraft.begin(first:1,last:1,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"second");second.autoRunID=UUID().uuidString;second.pages[0].newPeople=[];second.pages[0].dialogue = .init(quotes:second.pages[0].source.quotes.map{.init(id:$0.id,personID:second.pages[0].source.protects($0.range) ? nil:"p-b")})
        try db.write{try AIAnalysisRealmStore.beginAutoRun(realm:db,draft:second);XCTAssertEqual(try AIAnalysisRealmStore.applyAutoPage(realm:db,draft:second,page:second.pages[0]),1)}
        let newer=try XCTUnwrap(rows(1).first{!manualIDs.contains($0.id)}?.id)
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.undoAutoRun(realm:db,draft:complete),0)}
        XCTAssertNotNil(FixedChapterDialogueAssignments.find(db,novelID:novel,chapter:1,id:newer))
    }
    func testFiftyPageInferenceStageRequestBudgetsAreIndependent()async throws {
        // Exercises the production request runner, not the still-bounded
        // five-page batch UI/checkpoint format.
        let model=Model()
        for page in 1...50 {
            let body="合成ページ\(page)。「一」"
            let snapshot=try AIAnalysisSnapshot(novelID:"fifty-stage-requests",chapter:page,content:body,people:people,ranges:ManualDialogueDetector.candidates(body).map(\.range),protectedRanges:[])
            _=try await AIAnalysisRunner.run(snapshot:snapshot,mode:.people,context:32000,client:model){_,_ in}
            _=try await AIAnalysisRunner.run(snapshot:snapshot,mode:.dialogue,context:32000,client:model){_,_ in}
        }
        XCTAssertEqual(model.calls.count,100)
    }
    func testAutomaticRunCannotResumeApplyOrUndoInUnrelatedRealm()async throws {
        let original=try realm(),other=try realm();try seed(original);try seed(other)
        let novel="synthetic-novel"
        for db in [original,other] {try db.write{db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue}}
        let source=try AIAnalysisRealmStore.snapshot(realm:original,novelID:novel,chapter:1)
        var draft=try AIBatchDraft.begin(first:1,last:1,source:source,rule:"japanese",connectionID:UUID().uuidString,identity:"synthetic",automatic:true)
        try original.write{try AIAnalysisRealmStore.beginAutoRun(realm:original,draft:draft)}
        draft.pages[0].newPeople=[];draft.pages[0].dialogue = .init(quotes:source.quotes.map{.init(id:$0.id,personID:"p-a")})
        try original.write{XCTAssertEqual(try AIAnalysisRealmStore.applyAutoPage(realm:original,draft:draft,page:draft.pages[0]),source.quotes.count)}
        XCTAssertThrowsError(try AIAnalysisRealmStore.autoStatus(realm:other,draft:draft))
        XCTAssertThrowsError(try other.write{_ = try AIAnalysisRealmStore.applyAutoPage(realm:other,draft:draft,page:draft.pages[0])})
        XCTAssertThrowsError(try other.write{_ = try AIAnalysisRealmStore.undoAutoRun(realm:other,draft:draft)})
        XCTAssertTrue(FixedChapterDialogueAssignments.rows(other,novelID:novel).isEmpty)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(original,novelID:novel).count,source.quotes.count)
        XCTAssertTrue(original.objects(RealmManualDialogueAssignment.self).isEmpty)
        try original.write{XCTAssertEqual(try AIAnalysisRealmStore.undoAutoRun(realm:original,draft:draft),source.quotes.count)}
        XCTAssertThrowsError(try original.write{_ = try AIAnalysisRealmStore.applyAutoPage(realm:original,draft:draft,page:draft.pages[0])})
    }
    func testLongBatchFiftyReviewResumesAtPage49AfterQuota()async throws {
        final class LongModel:AITextCompleting {
            var calls:[AIAnalysisPrompt]=[],stopAt:Int?=98
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                calls.append(prompt);if calls.count==stopAt{throw AIAnalysisError.quota}
                let input=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
                let rows=input["targets"] as? [[String:Any]]
                let response:[String:Any]=rows.map{["assignments":$0.map{["quote_id":$0["quote_id"] as! String,"person_id":"p-a"]}]} ?? ["people":[]]
                return String(decoding:try JSONSerialization.data(withJSONObject:response),as:UTF8.self)
            }
        }
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let model=LongModel(),store=AIBatchReviewStore(directory:dir),novel="fifty-review"
        let load:(Int)throws->AIAnalysisSnapshot={page in let body="合成\(page)。「一」";return try .init(novelID:novel,chapter:page,content:body,people:self.people,ranges:ManualDialogueDetector.candidates(body).map(\.range),protectedRanges:[])}
        let initial=try AIBatchDraft.begin(first:1,last:50,source:load(1),rule:"japanese",connectionID:UUID().uuidString,identity:"synthetic")
        XCTAssertThrowsError(try AIBatchDraft.begin(first:1,last:51,source:load(1),rule:"japanese",connectionID:UUID().uuidString,identity:"synthetic"))
        try store.save(initial)
        do{_ = try await AIBatchRunner.run(initial,load:load,rule:{"japanese"},client:model,context:32000,checkpoint:{try store.save($0)},progress:{_,_ in});XCTFail("quota expected")}catch{XCTAssertEqual(error as? AIAnalysisError,.quota)}
        let reopened=AIBatchReviewStore(directory:dir),partial=try XCTUnwrap(reopened.load(novel));XCTAssertEqual(partial.completedPages,48);XCTAssertEqual(partial.pages.last?.chapter,49);XCTAssertNotNil(partial.pages.last?.newPeople);XCTAssertEqual(partial.pages.last?.stage?.mode,.dialogue);XCTAssertEqual(partial.pages.last?.stage?.responseUnknown,false)
        let edited:(Int)throws->AIAnalysisSnapshot={page in
            guard page==1 else{return try load(page)}
            let body="編集済み。「一」";return try .init(novelID:novel,chapter:page,content:body,people:self.people,ranges:ManualDialogueDetector.candidates(body).map(\.range),protectedRanges:[])
        }
        do{_ = try await AIBatchRunner.run(partial,load:edited,rule:{"japanese"},client:model,context:32000,checkpoint:{try reopened.save($0)},progress:{_,_ in});XCTFail("edited completed page must stop resume")}catch{XCTAssertEqual(error as? AIAnalysisError,.stale)}
        XCTAssertEqual(model.calls.count,98)
        let completed=try await AIBatchRunner.run(partial,load:load,rule:{"japanese"},client:model,context:32000,checkpoint:{try reopened.save($0)},progress:{_,_ in})
        XCTAssertEqual(completed.completedPages,50);XCTAssertEqual(model.calls.count,101);XCTAssertEqual(model.calls[97].user,model.calls[98].user);XCTAssertEqual(Set(model.calls.map(\.user)).count,100)
        XCTAssertTrue(try XCTUnwrap(AIBatchReviewStore(directory:dir).load(novel)).complete)
    }
    func testLongBatchAutomaticAcrossInternalWindow()async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let db=try realm();try seed(db);let novel="synthetic-novel"
        try db.write{db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue;for page in 1...51{RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:"合成\(page)。「一」",novelID:novel,chapterNumber:page,downloadDate:Date()))}}
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)},rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        let initial=try AIBatchDraft.begin(first:1,last:51,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"synthetic",automatic:true)
        try db.write{try AIAnalysisRealmStore.beginAutoRun(realm:db,draft:initial)}
        let store=AIBatchReviewStore(directory:dir),model=Model();try store.save(initial)
        let complete=try await AIBatchRunner.run(initial,load:load,rule:rule,client:model,context:32000,checkpoint:{value in
            try store.save(value);let count=try AIAnalysisRealmStore.autoStatus(realm:db,draft:value).0
            for page in value.pages.filter({$0.dialogue != nil}).dropFirst(count){try db.write{_ = try AIAnalysisRealmStore.applyAutoPage(realm:db,draft:value,page:page)}}
        },progress:{_,_ in})
        XCTAssertEqual(complete.completedPages,51);XCTAssertEqual(model.calls.count,102);XCTAssertEqual(try AIAnalysisRealmStore.autoStatus(realm:db,draft:complete).0,51)
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:novel).count,51)
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.undoAutoRun(realm:db,draft:complete),51)}
        XCTAssertTrue(FixedChapterDialogueAssignments.rows(db,novelID:novel).isEmpty)
        XCTAssertEqual(db.objects(RealmManualDialogueChapterAssignments.self).count,51)
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
    }
    func testSplitCheckpointSkipsVerifiedChunksAndDistinguishesUnknown()async throws {
        let value=String(repeating:"地の文。「合成セリフです」\n",count:80),snapshot=try snapshot(value)
        let model=Model();model.failAt=2;var saved:AIAnalysisStageCheckpoint?
        do{_ = try await AIAnalysisRunner.run(snapshot:snapshot,mode:.dialogue,context:4096,client:model,checkpoint:{saved=$0}){_,_ in};XCTFail("expected failure")}catch{XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        let checkpoint=try XCTUnwrap(saved);XCTAssertEqual(checkpoint.completed,1);XCTAssertTrue(checkpoint.responseUnknown);XCTAssertGreaterThan(checkpoint.pending.count,0)
        let decoded=try JSONDecoder().decode(AIAnalysisStageCheckpoint.self,from:JSONEncoder().encode(checkpoint))
        let result=try await AIAnalysisRunner.run(snapshot:snapshot,mode:.dialogue,context:4096,client:model,resume:decoded,checkpoint:{saved=$0}){_,_ in}
        XCTAssertEqual(result.quotes.count,snapshot.quotes.count);XCTAssertEqual(model.calls.filter{$0.user==model.calls[0].user}.count,1);XCTAssertEqual(model.calls.filter{$0.user==model.calls[1].user}.count,2);XCTAssertEqual(saved?.responseUnknown,false)
    }
    func testAvatarRecommendationSharedPromptValidationAndPalette()async throws {
        final class Icons:AITextCompleting {
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                let payload=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let candidates=try XCTUnwrap(payload["avatar_candidates"] as? [[String:Any]]);XCTAssertEqual(candidates.count,ManualDialogueAvatar.aiCandidates().count);XCTAssertGreaterThan(candidates.count,0);XCTAssertTrue(candidates.allSatisfy{Set($0.keys)==["id","name"]});XCTAssertNil(payload["localAvatarStyles"])
                let rows:[[String:Any]]=[
                    ["candidate_id":"a","name":"新規甲","evidence":"新規甲がいた","avatar_id":27],
                    ["candidate_id":"b","name":"新規乙","evidence":"新規乙がいた","avatar_id":27],
                    ["candidate_id":"c","name":"新規丙","evidence":"新規丙がいた","avatar_id":999],
                    ["candidate_id":"d","name":"新規丁","evidence":"新規丁がいた"]]
                return String(decoding:try JSONSerialization.data(withJSONObject:["people":rows]),as:UTF8.self)
            }
        }
        let content="新規甲がいた。新規乙がいた。新規丙がいた。新規丁がいた。"
        let occupied=ManualDialogueAvatarStyle(artwork:27)
        let snapshot=try AIAnalysisSnapshot(novelID:"test-icons",chapter:1,content:content,people:[],ranges:[],protectedRanges:[],localAvatarStyles:[occupied])
        let result=try await AIAnalysisRunner.run(snapshot:snapshot,mode:.people,context:32000,client:Icons()){_,_ in}
        let styles=try result.people.map{try XCTUnwrap($0.avatarStyle)}
        XCTAssertEqual(styles.map(\.artwork),[27,27,ManualDialogueAvatar.unknownArtwork,ManualDialogueAvatar.unknownArtwork]);XCTAssertNotEqual(styles[0],styles[1]);XCTAssertNotEqual(styles[0].background,occupied.background);XCTAssertNotEqual(styles[0].shape,occupied.shape);XCTAssertNotEqual(styles[0].border,occupied.border)
        let draft=try AIBatchDraft.begin(first:1,last:1,source:snapshot,rule:"japanese",connectionID:UUID().uuidString,identity:"test")
        let finished=try await AIBatchRunner.run(draft,load:{_ in snapshot},rule:{"japanese"},client:Icons(),context:32000,checkpoint:{_ in},progress:{_,_ in})
        XCTAssertEqual(finished.newPeople.compactMap(\.avatarStyle),styles)
        let decoded=try JSONDecoder().decode(AIBatchDraft.self,from:JSONEncoder().encode(finished));try decoded.validateStructure();XCTAssertEqual(decoded.newPeople.compactMap(\.avatarStyle),styles)
        let voice=RealmSpeakerSetting();voice.aiGenderImpression="feminine";let candidate=SpeakerAICandidate(voice)
        XCTAssertTrue(ManualDialogueAvatar.Category.feminine.artworks.contains(ManualDialogueAvatar.recommendedStyle(artwork:nil,voice:candidate,identity:"a",occupied:[]).artwork))
    }
    func testBatchRunSessionStopsImmediatelyButDrainsBeforeAnotherRun()async throws {
        final class HeldModel:AITextCompleting {
            let inner=Model();var count=0,hold:CheckedContinuation<String,Error>?
            func complete(_ prompt:AIAnalysisPrompt)async throws->String {
                count+=1;if count==3{return try await withCheckedThrowingContinuation{hold=$0}}
                return try await inner.complete(prompt)
            }
        }
        let load:(Int)throws->AIAnalysisSnapshot={chapter in
            try .init(novelID:"batch-session",chapter:chapter,content:self.text,people:self.people,ranges:ManualDialogueDetector.candidates(self.text).map(\.range),protectedRanges:[])
        }
        let initial=try AIBatchDraft.begin(first:1,last:2,source:load(1),rule:"japanese",connectionID:UUID().uuidString,identity:"synthetic")
        var saved=initial,completed=0,failed=0,awake=false,released=false
        let session=AIBatchRunSession(idleTimer:AppIdleTimerCoordinator(read:{awake},write:{awake=$0})),held=HeldModel()
        func start(_ value:AIBatchDraft,_ model:AITextCompleting)->Bool {session.start(value,load:load,rule:{"japanese"},client:model,context:32000,checkpoint:{saved=$0},complete:{saved=$0;completed+=1},failed:{_ in failed+=1})}
        XCTAssertTrue(start(initial,held));XCTAssertTrue(session.running);XCTAssertTrue(awake)
        XCTAssertFalse(start(initial,held))
        for _ in 0..<1000 where held.hold==nil {try await Task.sleep(nanoseconds:1_000_000)}
        XCTAssertNotNil(held.hold);XCTAssertEqual(saved.completedPages,1);XCTAssertEqual(saved.pages.count,2)
        session.stop();XCTAssertFalse(session.running);XCTAssertTrue(session.busy);XCTAssertFalse(awake)
        XCTAssertFalse(start(saved,Model()))
        session.leave{released=true};XCTAssertFalse(released)
        held.hold?.resume(returning:"{\"people\":[]}");held.hold=nil
        for _ in 0..<1000 where session.busy {try await Task.sleep(nanoseconds:1_000_000)}
        XCTAssertFalse(session.busy);XCTAssertTrue(released);XCTAssertEqual(completed,0);XCTAssertEqual(failed,0);XCTAssertEqual(saved.completedPages,1);XCTAssertNil(saved.pages[1].newPeople)
        let fast=Model();XCTAssertTrue(start(saved,fast));XCTAssertFalse(start(saved,fast))
        for _ in 0..<1000 where session.busy {try await Task.sleep(nanoseconds:1_000_000)}
        XCTAssertFalse(session.running);XCTAssertFalse(session.busy);XCTAssertFalse(awake);XCTAssertEqual(completed,1);XCTAssertEqual(failed,0);XCTAssertEqual(saved.completedPages,2);XCTAssertEqual(fast.calls.count,2)
    }
    func testBatchMergeThreePagesPreservesProvenanceAndExistingAssignments()throws {
        let db=try realm();try seed(db)
        let novel="synthetic-novel",names=["ラディック","バーボ・ラディック","バーボ"]
        let bodies=names.map{$0+"が言った。「候補」「手動」"}
        try db.write{
            let voice=RealmSpeakerSetting();voice.name="fixed-voice";voice.type="AVSpeechSynthesizer";db.add(voice)
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (index,body) in bodies.enumerated(){RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:index+1,downloadDate:Date()))}
            let a=RealmManualDialogueAssignment();a.novelID=novel;a.chapterNumber=1;a.contentHash=ManualDialogueDetector.hash(bodies[0]);let r=ManualDialogueDetector.candidates(bodies[0]).last!.range;a.location=r.location;a.length=r.length;a.kind="person";a.personID="p-a";db.add(a)
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)},rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        let ids=names.map{_ in UUID().uuidString}
        var draft=try AIBatchDraft.begin(first:1,last:3,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"test")
        for i in 0..<3 {
            let source=try AIBatchDraft.source(load(i+1));let p=AIBatchPerson(id:ids[i],name:names[i],evidence:names[i]+"が言った")
            let page=AIBatchPage(source:source,newPeople:[p],dialogue:.init(quotes:source.quotes.map{.init(id:$0.id,personID:source.protects($0.range) ? nil:ids[i])}))
            if i==0{draft.pages[0]=page}else{draft.pages.append(page)}
        }
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIBatchReviewStore(directory:dir),owner=UUID();XCTAssertTrue(store.acquire(novel,owner:owner));defer{store.release(novel,owner:owner)};try store.save(draft)
        let context=AIBatchPageReviewContext(novelID:novel,chapter:1,lastChapter:3,store:store,owner:owner,load:load,rule:rule)
        try context.merge(ids[1],into:ids[0]);try context.merge(ids[2],into:ids[0]);try context.setVoice(ids[0],voice:"fixed-voice")
        let avatar=String(decoding:try JSONEncoder().encode(ManualDialogueAvatarStyle(artwork:27)),as:UTF8.self)
        try context.setAvatar(ids[0],style:avatar)
        let saved=try context.current();XCTAssertEqual(saved.detectedPages(ids[0]),[1,2,3]);XCTAssertEqual(saved.newPeople.map(\.name),names)
        XCTAssertEqual(saved.visibleNewPeople.map(\.id),[ids[0]]);XCTAssertEqual(saved.newPeople.map(\.evidence),names.map{$0+"が言った"})
        XCTAssertEqual(saved.inferenceDictionary.first{$0.id==ids[0]}?.aliases,Array(names.dropFirst()));XCTAssertFalse(saved.inferenceDictionary.contains{$0.id==ids[1] || $0.id==ids[2]})
        XCTAssertEqual(saved.pages.flatMap{saved.effectiveQuotes($0)}.compactMap(\.personID),Array(repeating:ids[0],count:5));XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:ids[0]));XCTAssertThrowsError(try context.setVoice("p-a",voice:""))
        var existing=saved;try existing.mergePerson(ids[0],into:"p-b");XCTAssertEqual(existing.pages.flatMap{existing.effectiveQuotes($0)}.compactMap(\.personID),Array(repeating:"p-b",count:5));XCTAssertTrue(existing.newPeople.allSatisfy{!existing.isAccepted($0.id)})
        try db.write{let result=try AIAnalysisRealmStore.applyBatch(realm:db,draft:existing);XCTAssertEqual(result.newPeople,0);XCTAssertEqual(result.assignments,5);let p=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b"));XCTAssertEqual(p.speakerID,"");XCTAssertEqual(p.avatarStyleJSON,"");XCTAssertEqual(try CharacterAliases.decode(p.aliasesJSON,canonical:p.name),names);XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("personID = 'p-a'").count,1);db.cancelWrite()}
        try db.write{let result=try AIAnalysisRealmStore.applyBatch(realm:db,draft:saved);XCTAssertEqual(result.newPeople,1);XCTAssertEqual(result.assignments,5)}
        let target=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:ids[0]));XCTAssertEqual(target.speakerID,"fixed-voice");XCTAssertEqual(target.avatarStyleJSON,avatar);XCTAssertEqual(try CharacterAliases.decode(target.aliasesJSON,canonical:target.name),Array(names.dropFirst()));XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("personID = 'p-a'").count,1)
    }
    func testBatchPageReviewPersistsCorrectionsDuringPartialRunAndProtectsRealm()async throws {
        let db=try realm();try seed(db);let novel="synthetic-novel",body1="次郎が登場。「一」「保護」",body2="次郎は続けた。「二」"
        try db.write{
            db.object(ofType:RealmNovel.self,forPrimaryKey:novel)?.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
            for (i,body) in [body1,body2].enumerated(){RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:i+1,downloadDate:Date()))}
            let a=RealmManualDialogueAssignment();a.novelID=novel;a.chapterNumber=1;a.contentHash=ManualDialogueDetector.hash(body1);let range=ManualDialogueDetector.candidates(body1).last!.range;a.location=range.location;a.length=range.length;a.kind="person";a.personID="p-a";db.add(a)
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)},rule={try AIAnalysisRealmStore.batchRule(realm:db,novelID:novel)}
        var partial=try AIBatchDraft.begin(first:1,last:2,source:load(1),rule:rule(),connectionID:UUID().uuidString,identity:"synthetic")
        let person=UUID().uuidString,first=partial.pages[0].source.quotes[0].id,protected=partial.pages[0].source.quotes[1].id
        partial.pages[0].newPeople=[.init(id:person,name:"次郎",evidence:"次郎が登場")];partial.pages[0].dialogue = .init(quotes:[.init(id:first,personID:person),.init(id:protected,personID:nil)])
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIBatchReviewStore(directory:dir),owner=UUID();XCTAssertTrue(store.acquire(novel,owner:owner));defer{store.release(novel,owner:owner)};try store.save(partial)
        let context=AIBatchPageReviewContext(novelID:novel,chapter:1,lastChapter:2,store:store,owner:owner,load:load,rule:rule)
        XCTAssertThrowsError(try context.revise(chapter:1,quotes:[protected],personID:"p-b"));XCTAssertThrowsError(try context.revise(chapter:2,quotes:[first],personID:"p-b"))
        try context.revise(chapter:1,quotes:[first],personID:nil);var saved=try context.current();XCTAssertFalse(saved.mayApply(saved.effectiveQuotes(saved.pages[0])[0]))
        try context.revise(chapter:1,quotes:[first],personID:"p-b");saved=try context.current();XCTAssertEqual(saved.effectiveQuotes(saved.pages[0])[0].personID,"p-b")
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1);XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person))
        let model=BatchModel();model.failDialogue=false
        var complete=try await AIBatchRunner.run(saved,load:load,rule:rule,client:model,context:32000,checkpoint:{try store.save($0)},progress:{_,_ in})
        XCTAssertEqual(complete.effectiveQuotes(complete.pages[0])[0].personID,"p-b");XCTAssertEqual(model.requests.count,2)
        try context.setAccepted(personID:person,accepted:false);complete=try context.current();XCTAssertFalse(complete.mayApply(complete.effectiveQuotes(complete.pages[1])[0]))
        XCTAssertThrowsError(try context.setAccepted(personID:"p-a",accepted:false))
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1);XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person))
        try db.write{let summary=try AIAnalysisRealmStore.applyBatch(realm:db,draft:complete);XCTAssertEqual(summary.newPeople,0);XCTAssertEqual(summary.assignments,1)}
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("personID = 'p-a'").count,1);XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("personID = 'p-b'").count,1)
    }
    final class Model:AITextCompleting {
        var calls:[AIAnalysisPrompt]=[],rejectOnce=false,failAt:Int?,hold:CheckedContinuation<String,Error>?
        var suspend=false
        func complete(_ prompt:AIAnalysisPrompt)async throws->String {
            calls.append(prompt)
            if suspend{return try await withCheckedThrowingContinuation{hold=$0}}
            if rejectOnce,calls.count==1{throw AIAnalysisError.contextLimit}
            if calls.count==failAt{throw AIAnalysisError.incomplete}
            let d=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
            let result:[String:Any]
            if let targets=d["targets"] as? [[String:Any]] {
                result=["assignments":targets.map{["quote_id":$0["quote_id"] as! String,"person_id":"p-a"]}]
            } else{result=["people":(d["page_text"] as? String ?? "").contains("花子は言った") ? [["candidate_id":"p0","name":"花子","evidence":"花子は言った"]] : []]}
            return String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
        }
    }
    func testWholePageAndForcedSplitYieldExactlyOneResultPerQuote()async throws {
        let s=try snapshot(),whole=Model(),split=Model();split.rejectOnce=true
        let a=try await AIAnalysisRunner.run(snapshot:s,mode:.dialogue,context:32000,client:whole){_,_ in}
        let b=try await AIAnalysisRunner.run(snapshot:s,mode:.dialogue,context:32000,client:split){_,_ in}
        XCTAssertEqual(a.quotes.sorted{$0.id<$1.id},b.quotes.sorted{$0.id<$1.id});XCTAssertEqual(a.quotes.count,3)
        XCTAssertEqual(whole.calls.count,1);XCTAssertEqual(split.calls.count,3)
        XCTAssertNotEqual(split.calls[0].user,split.calls[1].user)
    }
    func testPlanningReservesDictionaryInstructionsOutputAndKeepsQuotesWhole()throws {
        let s=try snapshot(String(repeating:text+"\n",count:25))
        let chunks=try AIAnalysisPlanner.chunks(s,mode:.dialogue,context:8192)
        XCTAssertGreaterThan(chunks.count,1);XCTAssertEqual(Set(chunks.flatMap{$0.targets.map(\.id)}),Set(s.quotes.map(\.id)))
        XCTAssertEqual(chunks.flatMap(\.targets).count,s.quotes.count)
        for chunk in chunks {
            let p=try AIAnalysisPlanner.prompt(s,mode:.dialogue,chunk:chunk);XCTAssertLessThanOrEqual(p.estimatedInputTokens+p.outputBudget+256,8192)
            let slice=String(s.content[try XCTUnwrap(Range(chunk.range,in:s.content))])
            for q in chunk.targets{XCTAssertTrue(slice.contains(q.text))}
        }
    }
    func testIndivisibleQuoteAndOversizedDictionaryAreActionableErrors()throws {
        XCTAssertThrowsError(try AIAnalysisPlanner.chunks(snapshot("「"+String(repeating:"長",count:5000)+"」"),mode:.dialogue,context:4096)){XCTAssertEqual($0 as? AIAnalysisError,.contextLimit)}
        let dictionary=(0..<500).map{AIAnalysisPerson(id:"p\($0)",name:String(repeating:"長",count:100),speakerID:"")}
        let s=try AIAnalysisSnapshot(novelID:"n",chapter:1,content:"「短文」",people:dictionary,ranges:[NSRange(location:0,length:4)],protectedRanges:[])
        XCTAssertThrowsError(try AIAnalysisPlanner.chunks(s,mode:.dialogue,context:8192))
    }
    func testDictionarySplitsPreserveEveryCharacterAndDoNotCutQuotes()throws {
        let s=try snapshot(String(repeating:text+"\n",count:120))
        // The current full avatar catalog alone overflows the extraction plan at 4K.
        let empty=AIAnalysisChunk(range:NSRange(location:0,length:0),targets:[])
        XCTAssertThrowsError(try AIAnalysisPlanner.prompt(s,mode:.people,chunk:empty,context:4096)) {
            XCTAssertEqual($0 as? AIAnalysisError,.contextLimit)
        }
        let chunks=try AIAnalysisPlanner.chunks(s,mode:.people,context:8192)
        XCTAssertGreaterThan(chunks.count,1)
        var all=""
        for c in chunks {all+=String(s.content[try XCTUnwrap(Range(c.ownedRange ?? c.range,in:s.content))]);for q in s.quotes {let overlap=NSIntersectionRange(c.range,q.range);XCTAssertTrue(overlap.length==0 || overlap==q.range)}}
        XCTAssertEqual(all,s.content)
    }
    func testMalformedDuplicateMissingUnknownAndInvalidPersonResults()throws {
        let s=try snapshot(),chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:s.quotes)
        let good=s.quotes.map{["quote_id":$0.id,"person_id":"UNKNOWN"]}
        let parsed=try AIAnalysisParser.parse(json(["assignments":good]),snapshot:s,mode:.dialogue,chunk:chunk,sequence:0)
        XCTAssertTrue(parsed.quotes.allSatisfy{$0.personID==nil})
        for rows in [Array(good.dropLast()),[good[0],good[0],good[0]],s.quotes.map{["quote_id":$0.id,"person_id":"not-in-dictionary"]}] {
            XCTAssertThrowsError(try AIAnalysisParser.parse(json(["assignments":rows]),snapshot:s,mode:.dialogue,chunk:chunk,sequence:0))
        }
        XCTAssertThrowsError(try AIAnalysisParser.parse("```json {} ```",snapshot:s,mode:.dialogue,chunk:chunk,sequence:0))
    }
    func testDictionaryRequiresVerbatimNameEvidenceAndExplicitMerge()throws {
        let s=try snapshot(),chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:[])
        let good=["candidate_id":"x","name":"花子","evidence":"花子は言った"]
        XCTAssertEqual(try AIAnalysisParser.parse(json(["people":[good]]),snapshot:s,mode:.people,chunk:chunk,sequence:0).people.first?.name,"花子")
        XCTAssertEqual(Set(try AIAnalysisParser.parse(json(["people":[good,good]]),snapshot:s,mode:.people,chunk:chunk,sequence:0).people.map(\.id)).count,2)
        XCTAssertTrue(try AIAnalysisParser.parse(json(["people":[["candidate_id":"x","name":"架空","evidence":"ここにはいない"]]]),snapshot:s,mode:.people,chunk:chunk,sequence:0).people.isEmpty)
    }
    func testPartialFailureIsNotCompletedResultAndCancelDiscardsLateResponse()async throws {
        let s=try snapshot(),client=Model();client.rejectOnce=true;client.failAt=3
        do{_ = try await AIAnalysisRunner.run(snapshot:s,mode:.dialogue,context:32000,client:client){_,_ in};XCTFail()}catch{XCTAssertEqual(error as? AIAnalysisError,.incomplete)}
        let session=AIAnalysisSession(),held=Model();held.suspend=true
        session.start(snapshot:s,mode:.dialogue,context:32000,client:held,identity:"one")
        while held.hold==nil {await Task.yield()}
        session.cancel();held.hold?.resume(returning:"{}");held.hold=nil
        for _ in 0..<20{await Task.yield()}
        XCTAssertNil(session.result);XCTAssertFalse(session.running)
    }
    func testRootAndVersionedEndpointNormalizationPreservesPrefixes()throws {
        for (raw,expected) in [("http://172.21.139.109:1234","http://172.21.139.109:1234/v1"),("http://localhost:1234/v1/","http://localhost:1234/v1"),("https://example.invalid/proxy/api/","https://example.invalid/proxy/api/v1"),("https://example.invalid/proxy/v1","https://example.invalid/proxy/v1")] {
            XCTAssertEqual(try AICompatibleEndpoint.normalized(raw).absoluteString,expected)
        }
        for invalid in ["http://example.invalid","https://user:password@example.invalid","https://example.invalid?key=x"]{XCTAssertThrowsError(try AICompatibleEndpoint.normalized(invalid))}
        XCTAssertFalse(AICompatibleEndpoint.keyPermitted(try AICompatibleEndpoint.normalized("http://172.21.139.109:1234")))
    }
    func realm()throws->Realm {try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))}
    func seed(_ realm:Realm)throws {
        try realm.write {
            let n=RealmNovel();n.novelID="synthetic-novel";n.title="架空";n.type = .UserCreated;realm.add(n)
            RealmStoryBulk.SetStoryWith(realm:realm,story:Story(url:"",subtitle:"架空",content:text,novelID:n.novelID,chapterNumber:1,downloadDate:Date()))
            for p in people{let row=RealmManualDialoguePerson();row.id=p.id;row.novelID=n.novelID;row.name=p.name;row.speakerID=p.speakerID;realm.add(row)}
        }
    }
    func testSelectedDictionaryApplyAddsOnlyChosenAndNeverChangesExistingVoice()throws {
        let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let values=[AIPersonProposal(id:"a",name:"花子",evidence:"花子は言った"),.init(id:"b",name:"答えた",evidence:"太郎は答えた")]
        try db.write{let count=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:s,proposals:values,selected:["a","b"],mergeTargets:["a":"p-a"]);XCTAssertEqual(count.newPeople,1)}
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.speakerID,"fixed-voice")
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,3)
        let newPerson=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).filter("name = '答えた'").first);XCTAssertEqual(ManualDialogueAvatarStyle.decode(newPerson.avatarStyleJSON)?.artwork,ManualDialogueAvatar.unknownArtwork)
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:s,proposals:values,selected:["b"],mergeTargets:[:])}) // stale snapshot prevents repeated duplicate apply
    }
    func testExistingVoiceOnlyEligibilityAndLateAssignment()throws {
        let db=try realm();try seed(db);let novel="synthetic-novel"
        try db.write {
            for (id,allowed,deleted) in [("fixed-voice",true,false),("excluded-voice",false,false),("deleted-voice",true,true)] {
                let setting=RealmSpeakerSetting();setting.name=id;setting.type="AVSpeechSynthesizer";setting.aiVoiceFeatures="calm";setting.aiVoiceBinding=SpeakerAIProfile.binding(setting);setting.aiVoiceCandidate=allowed;setting.isDeleted=deleted;db.add(setting)
            }
            for (id,name,voice) in [("p-c","次郎","deleted-voice"),("p-d","三郎","excluded-voice"),("p-e","四郎","missing-voice")] {
                let person=RealmManualDialoguePerson();person.id=id;person.name=name;person.novelID=novel;person.speakerID=voice;db.add(person)
            }
            RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:"花子、太郎、次郎、三郎、四郎がいる。",novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        let single=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1,includeVoiceOnly:true)
        let batch=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1)
        XCTAssertEqual(single.voiceOnlyPersonIDs,Set(["p-b","p-c","p-e"]));XCTAssertNil(batch.voiceOnlyPersonIDs)
        XCTAssertEqual(single.voiceCandidates,batch.voiceCandidates)
        let restored=try JSONDecoder().decode(AIAnalysisSnapshot.self,from:JSONEncoder().encode(single))
        XCTAssertEqual(restored.voiceOnlyPersonIDs,single.voiceOnlyPersonIDs)
        let pool=try XCTUnwrap(single.voiceCandidates.first)
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:single.content.utf16.count),targets:[])
        let prompt=try AIAnalysisPlanner.prompt(single,mode:.people,chunk:chunk)
        let payload=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
        XCTAssertEqual(payload["voice_only_person_ids"] as? [String],["p-b","p-c","p-e"])
        XCTAssertFalse(try AIAnalysisPlanner.prompt(batch,mode:.people,chunk:chunk).user.contains("voice_only_person_ids"))
        let names=["花子","太郎","次郎","三郎","四郎"]
        let rows:[[String:Any]]=names.map{["candidate_id":$0,"name":$0,"evidence":single.content,"voice_candidate_id":pool.id,"voice_reason":"synthetic","avatar_id":1]}
        let answer=try json(["people":rows])
        let proposals=try AIAnalysisParser.parse(answer,snapshot:single,mode:.people,chunk:chunk,sequence:0).people
        XCTAssertEqual(proposals.compactMap{$0.selectedVoice == nil ? nil:$0.name},["太郎","次郎","四郎"])
        XCTAssertTrue(proposals.allSatisfy{$0.recommendedArtwork==nil})
        XCTAssertTrue(try AIAnalysisParser.parse(answer,snapshot:batch,mode:.people,chunk:chunk,sequence:0).people.allSatisfy{$0.selectedVoice==nil})
        let p=try XCTUnwrap(proposals.first{$0.name=="太郎"}),q=try XCTUnwrap(proposals.first{$0.name=="次郎"})
        try db.write{db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")?.speakerID="excluded-voice"}
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:single,proposals:proposals,selected:[p.id],mergeTargets:[p.id:"voice:p-b"])}) {XCTAssertEqual($0 as? AIAnalysisError,.stale)}
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")?.speakerID,"excluded-voice")
        let fresh=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1,includeVoiceOnly:true)
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:fresh,proposals:proposals,selected:[q.id],mergeTargets:[q.id:"voice:p-c"]).voices,1)}
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-c")?.speakerID,"fixed-voice")
    }
    func testAssignmentsPreserveExistingAndDetectNewConcurrentManualChange()throws {
        let db=try realm();try seed(db);var s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let manual=RealmManualDialogueAssignment();manual.novelID=s.novelID;manual.chapterNumber=1;manual.contentHash=s.hash;manual.location=s.quotes[0].range.location;manual.length=s.quotes[0].range.length;manual.kind="speaker";manual.speakerID="fixed-manual"
        try db.write{db.add(manual)}
        s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:s.novelID,chapter:1)
        let proposals=s.quotes.map{AIQuoteProposal(id:$0.id,personID:"p-a")}
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:[s.quotes[1].id]),1)}
        XCTAssertEqual(manual.speakerID,"fixed-manual")
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:[s.quotes[1].id])})
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:[s.quotes[0].id])})
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:s.novelID,chapter:1).count,2)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1) // the seeded old row was not rewritten
    }
    func testStaleEditedDeletedChapterAndDeletedCharacterRefuseApply()throws {
        for mode in ["edited","deleted","person"] {
            let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
            try db.write {
                if mode=="edited" {RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:text+"変更",novelID:s.novelID,chapterNumber:1,downloadDate:Date()))}
                if mode=="deleted"{db.object(ofType:RealmNovel.self,forPrimaryKey:s.novelID)?.isDeleted=true}
                if mode=="person"{db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.isDeleted=true}
            }
            XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm:db,snapshot:s))
        }
    }
    func testCompatibleRequestsUseNormalizedModelAndChatPathsAndNoUnsupportedEffort()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP()
        let id=try store.addCompatible(baseURL:"http://localhost:1234/proxy/",key:"",backend:.standard)
        http.answer={request in
            if request.url!.path.hasSuffix("/models"){return(try JSONSerialization.data(withJSONObject:["data":[["id":"fixture-model"]]]),200)}
            return(try JSONSerialization.data(withJSONObject:["model":"fixture-model","choices":[["finish_reason":"stop","message":["content":"OK"]]]]),200)
        }
        let client=AICompatibleConnection(store:store,http:http);try await client.loadModels(id)
        var row=try store.record(id);row.selectModel("fixture-model");try store.update(row)
        _ = try await client.complete(id,prompt:.init(system:"s",user:"u",outputBudget:64))
        XCTAssertEqual(http.requests.map{$0.url!.path},["/proxy/v1/models","/proxy/v1/chat/completions"])
        XCTAssertNil(http.requests.last!.value(forHTTPHeaderField:"Authorization"))
        let body=try JSONSerialization.jsonObject(with:http.requests.last!.httpBody!) as! [String:Any]
        XCTAssertNil(body["reasoning_effort"]);XCTAssertEqual(body["model"] as? String,"fixture-model")
        http.answer={_ in(try JSONSerialization.data(withJSONObject:["model":"different","choices":[]]),200)}
        do{_ = try await client.complete(id,prompt:.init(system:"s",user:"u",outputBudget:64));XCTFail()}catch{XCTAssertEqual(error as? AIAnalysisError,.modelMismatch)}
    }
    func testOptionalCompatibleKeyIsSecretAndNeverSentToUnencryptedLAN()throws {
        let memory=AIMemorySecrets(),store=AIConnectionStore(file:nil,secrets:memory)
        let id=try store.addCompatible(baseURL:"https://example.invalid/prefix",key:"SYNTHETIC_KEY")
        XCTAssertEqual(try store.apiKey(id),"SYNTHETIC_KEY")
        let metadata=String(decoding:try JSONEncoder().encode(store.records),as:UTF8.self);XCTAssertFalse(metadata.contains("SYNTHETIC_KEY"))
        XCTAssertThrowsError(try store.addCompatible(baseURL:"http://192.168.0.2:1234",key:"SYNTHETIC_KEY"))
    }
    func testChatGPTResponsesUsesSelectedEffortStoreFalseStreamAndStrictCompletionModel()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),browser=AIConnectionTest.Browser()
        let id=try store.add(name:"合成ChatGPT",clientID:"oaiapp_fake")
        var row=try store.record(id);row.subject="sub";row.status = .connected;row.models=[.init(id:"fixture-model",name:"Fixture",efforts:["low"])];row.modelID="fixture-model";row.effort="low";row.inferenceTimeoutMinutes=60;try store.update(row)
        try store.saveTokens(.init(clientID:"oaiapp_fake",subject:"sub",access:"SYNTHETIC",refresh:"SYNTHETIC",idToken:"SYNTHETIC",expiry:Date().addingTimeInterval(3600),scopes:["chatgpt.tokens.use.direct"],pendingVerificationAt:nil),id:id)
        http.answer={_ in (Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"OK\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"model\":\"fixture-model\"}}\n\n".utf8),200)}
        let client=AIChatGPTConnection(store:store,http:http,browser:browser)
        let response=try await client.complete(id,prompt:.init(system:"system",user:"synthetic",outputBudget:128));XCTAssertEqual(response,"OK")
        XCTAssertEqual(http.requests.last!.url!.absoluteString,"https://api.openai.com/v1/responses")
        let body=try JSONSerialization.jsonObject(with:http.requests.last!.httpBody!) as! [String:Any]
        XCTAssertEqual(body["store"] as? Bool,false);XCTAssertEqual(body["stream"] as? Bool,true);XCTAssertEqual((body["reasoning"] as? [String:String])?["effort"],"low")
        XCTAssertEqual(http.requests.last!.timeoutInterval,3600)
        XCTAssertEqual(browser.count,0)
        http.answer={_ in(Data("data: {\"type\":\"response.created\"}\n\n".utf8),200)}
        do{_ = try await client.complete(id,prompt:.init(system:"s",user:"u",outputBudget:128));XCTFail()}catch{}
    }
    func testConfiguredClientRefusesChangedDestinationBeforeSending()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP()
        let id=try store.addCompatible(baseURL:"http://localhost:1234",key:"")
        var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[])];row.modelID="one";try store.update(row)
        let chat=AIChatGPTConnection(store:store,http:http,browser:AIConnectionTest.Browser()),compat=AICompatibleConnection(store:store,http:http)
        let client=try AIConfiguredAnalysisClient(store:store,id:id,chatGPT:chat,compatible:compat)
        row.baseURL="http://localhost:4321/v1";try store.update(row)
        do{_ = try await client.complete(.init(system:"s",user:"u",outputBudget:128));XCTFail()}catch{XCTAssertEqual(error as? AIAnalysisError,.stale)}
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testDialogueSplitsCoverLongNarrativeAndEveryQuoteWithoutSilentTruncation()throws {
        let s=try snapshot(String(repeating:"長い前置きの地の文。",count:300)+text+String(repeating:"長い後書き。",count:300))
        let chunks=try AIAnalysisPlanner.chunks(s,mode:.dialogue,context:4096)
        let joined=try chunks.map{String(s.content[try XCTUnwrap(Range($0.ownedRange ?? $0.range,in:s.content))])}.joined()
        XCTAssertEqual(joined,s.content);XCTAssertEqual(chunks.flatMap(\.targets).count,s.quotes.count)
        for c in chunks{let core=c.ownedRange ?? c.range;XCTAssertEqual(NSIntersectionRange(core,c.range),core)}
    }
    func testCompatibleEditClearsKeyOnURLChangeAndInvalidatesIdentity()throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets())
        let id=try store.addCompatible(baseURL:"https://example.invalid/old",key:"SYNTHETIC")
        let old=try store.record(id).analysisIdentity
        try store.updateCompatible(id,baseURL:"https://example.invalid/old",key:"SYNTHETIC_REPLACEMENT",context:8192)
        XCTAssertNotEqual(try store.record(id).analysisIdentity,old)
        try store.updateCompatible(id,baseURL:"https://other.invalid/new",key:nil,context:8192)
        XCTAssertNil(try store.apiKey(id));XCTAssertEqual(try store.record(id).modelID,"")
    }

    func testDictionaryContextRetryActuallyChangesPromptInsteadOfRepeatingFailure()async throws {
        let s=try snapshot(),client=Model();client.rejectOnce=true
        let result=try await AIAnalysisRunner.run(snapshot:s,mode:.people,context:32000,client:client){_,_ in}
        XCTAssertEqual(client.calls.count,3);XCTAssertFalse(result.people.isEmpty)
        XCTAssertNotEqual(client.calls[0].user,client.calls[1].user);XCTAssertNotEqual(client.calls[0].user,client.calls[2].user)
    }

    func testInferenceWaitIsBoundedWithoutChangingAuthenticationAndCatalogTimeouts() {
        for path in ["/v1/responses","/proxy/v1/chat/completions"] {
            let policy=AIURLSessionHTTP.timeoutPolicy(for:URL(string:"https://example.invalid"+path)!)
            XCTAssertEqual(policy.request,180);XCTAssertEqual(policy.resource,180)
        }
        for path in ["/v1/models","/api/accounts/oauth/token"] {
            let policy=AIURLSessionHTTP.timeoutPolicy(for:URL(string:"https://example.invalid"+path)!)
            XCTAssertEqual(policy.request,30);XCTAssertEqual(policy.resource,90)
        }
    }

    func testDeletedChapterBulkCannotBeAcceptedThroughOldSharedStoryCache()throws {
        let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let bulk=try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm:db,novelID:s.novelID,chapterNumber:1))
        try db.write{bulk.isDeleted=true}
        XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm:db,snapshot:s))
        let proposals=s.quotes.map{AIQuoteProposal(id:$0.id,personID:"p-a")}
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:[s.quotes[0].id])})
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,0)
    }
    func testReplacedChapterAssetCannotReuseOldCachedContentAtApply()throws {
        let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let bulk=try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm:db,novelID:s.novelID,chapterNumber:1))
        try db.write{bulk.OverrideStoryListAsset(storyArray:[Story(url:"",subtitle:"",content:text+"同期で本文が変化",novelID:s.novelID,chapterNumber:1,downloadDate:Date())])}
        XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm:db,snapshot:s))
    }

    func testTimeoutDefaultLegacyDecodePersistenceIndependenceAndInvalidInput()throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("connections.json"),secrets=AIMemorySecrets()
        let store=AIConnectionStore(file:file,secrets:secrets)
        let a=try store.add(name:"A",clientID:nil),b=try store.addCompatible(baseURL:"http://localhost:1234",key:"")
        XCTAssertEqual(try store.record(a).inferenceTimeoutSeconds,180)
        var legacy=try JSONSerialization.jsonObject(with:JSONEncoder().encode(store.record(a))) as! [String:Any]
        legacy.removeValue(forKey:"inferenceTimeoutMinutes")
        XCTAssertEqual(try JSONDecoder().decode(AIConnectionRecord.self,from:JSONSerialization.data(withJSONObject:legacy)).inferenceTimeoutSeconds,180)
        var row=try store.record(a);row.inferenceTimeoutMinutes=30;try store.update(row)
        let reloaded=AIConnectionStore(file:file,secrets:secrets)
        XCTAssertEqual(try reloaded.record(a).inferenceTimeoutSeconds,1800)
        XCTAssertEqual(try reloaded.record(b).inferenceTimeoutSeconds,180)
        for text in ["0","-1","nan","inf","1e309",""] {XCTAssertThrowsError(try AIConnectionRecord.validatedTimeoutMinutes(text))}
        for (text,value) in [("30",30.0),("60",60.0),("120",120.0),("0.5",0.5)] {XCTAssertEqual(try AIConnectionRecord.validatedTimeoutMinutes(text),value)}
        row.inferenceTimeoutMinutes = .infinity;XCTAssertThrowsError(try store.update(row))
    }
    func testTimeoutSnapshotPerChunkHasNoEarlierTransportLimit()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP()
        let id=try store.addCompatible(baseURL:"http://localhost:1234",key:"")
        var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[])];row.modelID="one";row.inferenceTimeoutMinutes=30;try store.update(row)
        let compatible=AICompatibleConnection(store:store,http:http)
        let client=try AIConfiguredAnalysisClient(store:store,id:id,chatGPT:AIChatGPTConnection(store:store,http:http,browser:AIConnectionTest.Browser()),compatible:compatible)
        http.answer={_ in(try JSONSerialization.data(withJSONObject:["model":"one","choices":[["finish_reason":"stop","message":["content":"OK"]]]]),200)}
        for _ in 0..<2 {
            _ = try await client.complete(.init(system:"s",user:"synthetic",outputBudget:64))
            row.inferenceTimeoutMinutes=60;try store.update(row)
        }
        XCTAssertEqual(http.requests.map(\.timeoutInterval),[1800,1800])
        let next=try AIConfiguredAnalysisClient(store:store,id:id,chatGPT:AIChatGPTConnection(store:store,http:http,browser:AIConnectionTest.Browser()),compatible:compatible)
        _ = try await next.complete(.init(system:"s",user:"synthetic",outputBudget:64))
        XCTAssertEqual(http.requests.last!.timeoutInterval,3600)
        for seconds in [180.0,1800,3600,7200] {
            for path in ["/v1/responses","/v1/chat/completions"] {
                let policy=AIURLSessionHTTP.timeoutPolicy(for:URL(string:"https://example.invalid"+path)!,inferenceTimeout:seconds)
                XCTAssertEqual(policy.request,seconds);XCTAssertEqual(policy.resource,seconds)
            }
        }
        let catalog=AIURLSessionHTTP.timeoutPolicy(for:URL(string:"https://example.invalid/v1/models")!,inferenceTimeout:3600)
        XCTAssertEqual(catalog.request,30);XCTAssertEqual(catalog.resource,90)
    }

}


private final class AIHangingURLProtocol:URLProtocol {
    static var started:XCTestExpectation?
    static var stopped:XCTestExpectation?
    override class func canInit(with request:URLRequest)->Bool{true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest{request}
    override func startLoading(){Self.started?.fulfill()}
    override func stopLoading(){Self.stopped?.fulfill()}
}

extension AIInferenceTest {
    func testCancellingActiveInferenceClosesMockTransportWithoutRetry()async throws {
        let started=expectation(description:"request started"),stopped=expectation(description:"transport stopped")
        AIHangingURLProtocol.started=started;AIHangingURLProtocol.stopped=stopped
        defer{AIHangingURLProtocol.started=nil;AIHangingURLProtocol.stopped=nil}
        let http=AIURLSessionHTTP(protocolClasses:[AIHangingURLProtocol.self])
        var request=URLRequest(url:URL(string:"https://synthetic.invalid/v1/chat/completions")!);request.timeoutInterval=3600
        let task=Task{try await http.send(request)}
        await fulfillment(of:[started],timeout:3)
        task.cancel()
        do{_ = try await task.value;XCTFail("Cancelled request must not complete")}
        catch{XCTAssertTrue(error is CancellationError || (error as NSError).code == NSURLErrorCancelled)}
        await fulfillment(of:[stopped],timeout:3)
    }
}


extension AIInferenceTest {
    func testSilentMockInferenceReachesItsOwnShortDeadline()async throws {
        let started=expectation(description:"silent mock started"),stopped=expectation(description:"deadline closed transport")
        AIHangingURLProtocol.started=started;AIHangingURLProtocol.stopped=stopped
        defer{AIHangingURLProtocol.started=nil;AIHangingURLProtocol.stopped=nil}
        let http=AIURLSessionHTTP(protocolClasses:[AIHangingURLProtocol.self])
        var request=URLRequest(url:URL(string:"https://synthetic.invalid/v1/chat/completions")!);request.timeoutInterval=0.1
        do{_ = try await http.send(request);XCTFail("Silent inference must time out")}
        catch{XCTAssertEqual((error as NSError).domain,NSURLErrorDomain);XCTAssertEqual((error as NSError).code,NSURLErrorTimedOut)}
        await fulfillment(of:[started,stopped],timeout:3)
    }
}


extension AIInferenceTest {
    func testIdleTimerOwnersPreserveOverlappingPlaybackGenerationAndPriorPolicy() {
        for prior in [false,true] {
            var disabled=prior
            let coordinator=AppIdleTimerCoordinator(read:{disabled},write:{disabled=$0})
            coordinator.set(true,owner:"speech-playback");coordinator.set(true,owner:"ai-1")
            coordinator.set(false,owner:"speech-playback");XCTAssertTrue(disabled)
            coordinator.set(true,owner:"manual-audio-generation");coordinator.set(false,owner:"ai-1");XCTAssertTrue(disabled)
            coordinator.set(false,owner:"manual-audio-generation");XCTAssertEqual(disabled,prior)
            coordinator.set(false,owner:"ai-1");XCTAssertEqual(disabled,prior)
        }
        var disabled=false
        let c=AppIdleTimerCoordinator(read:{disabled},write:{disabled=$0})
        c.set(true,owner:"ai-1");c.set(true,owner:"ai-2");c.set(false,owner:"ai-1");XCTAssertTrue(disabled)
        c.set(false,owner:"ai-2");XCTAssertFalse(disabled)
    }
    func testInferenceAwakeReleasedOnSuccessFailureCancelInactiveAndCleanup()async throws {
        for outcome in ["success","failure","cancel","inactive","cleanup"] {
            var disabled=false
            let coordinator=AppIdleTimerCoordinator(read:{disabled},write:{disabled=$0})
            let client=Model();client.suspend = !["success","failure"].contains(outcome)
            if outcome=="failure"{client.failAt=1}
            var session:AIAnalysisSession?=AIAnalysisSession(idleTimer:coordinator)
            session!.start(snapshot:try snapshot(),mode:.dialogue,context:32000,client:client,identity:"synthetic")
            XCTAssertTrue(disabled)
            for _ in 0..<100 {await Task.yield();if client.hold != nil || session?.running==false{break}}
            if outcome=="cancel"{session!.cancel()}
            if outcome=="inactive"{session!.becameInactive();XCTAssertNotNil(session!.message)}
            if outcome=="cleanup"{session=nil}
            if let held=client.hold{held.resume(returning:"{}");client.hold=nil}
            for _ in 0..<100 {await Task.yield();if !disabled{break}}
            XCTAssertFalse(disabled,outcome)
            if outcome=="cancel" || outcome=="inactive"{XCTAssertNil(session!.result);XCTAssertFalse(session!.running)}
        }
    }
}


extension AIInferenceTest {
    func testExitTimeoutDraftValidInvalidAndOtherConnectionPreservation()throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets())
        let a=try store.add(name:"A",clientID:nil),b=try store.add(name:"B",clientID:nil)
        var row=try store.record(a);row.inferenceTimeoutMinutes=30;try store.update(row)
        for invalid in ["","0","-2","NaN","infinity","bad"] {
            store.saveInferenceTimeoutDraft(invalid,id:a)
            XCTAssertEqual(try store.record(a).inferenceTimeoutMinutes,30);XCTAssertNotNil(store.timeoutSaveNotice)
        }
        store.saveInferenceTimeoutDraft("60",id:a)
        XCTAssertEqual(try store.record(a).inferenceTimeoutMinutes,60);XCTAssertNil(store.timeoutSaveNotice)
        XCTAssertEqual(try store.record(b).inferenceTimeoutSeconds,180)
    }
}


extension AIInferenceTest {
    func nativeModels(_ context:Int?,key:String="one",instances:[[String:Any]]?=nil)throws->Data {
        try JSONSerialization.data(withJSONObject:["models":[["key":key,"type":"llm","max_context_length":262144,"loaded_instances":instances ?? context.map{[["id":key,"config":["context_length":$0]]]} ?? []]]])
    }
    func testCapacityPriorityMigrationFreshnessAndModelEndpointInvalidation()throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),id=try store.addCompatible(baseURL:"https://example.invalid/proxy",key:"")
        var row=try store.record(id)
        XCTAssertEqual(row.compatibleBackend,.automatic);XCTAssertEqual(row.effectiveCapacity().context,8192);XCTAssertTrue(row.effectiveCapacity().source.contains("既定"))
        var old=try JSONSerialization.jsonObject(with:JSONEncoder().encode(row)) as! [String:Any]
        old.removeValue(forKey:"backend");old.removeValue(forKey:"runtimeCapacity");old["contextLimit"]=32768
        let legacy=try JSONDecoder().decode(AIConnectionRecord.self,from:JSONSerialization.data(withJSONObject:old))
        XCTAssertEqual(legacy.contextLimit,32768);XCTAssertEqual(legacy.compatibleBackend,.automatic)
        row.models=[.init(id:"one",name:"One",efforts:[]),.init(id:"two",name:"Two",efforts:[])];row.selectModel("one");row.contextLimit=32768;try store.update(row)
        row=try store.record(id);row.runtimeCapacity = .init(endpoint:row.baseURL!,modelID:"one",selection:.automatic,observedAt:Date(),context:8192);try store.update(row)
        XCTAssertEqual(try store.record(id).effectiveCapacity().context,8192)
        XCTAssertEqual(row.effectiveCapacity(now:Date().addingTimeInterval(61)).context,32768)
        row.selectModel("two");try store.update(row);XCTAssertNil(try store.record(id).runtimeCapacity)
        row=try store.record(id);row.runtimeCapacity = .init(endpoint:row.baseURL!,modelID:"two",selection:.automatic,observedAt:Date(),context:65536);try store.update(row)
        try store.updateCompatible(id,baseURL:"https://other.invalid/proxy",key:nil,context:32768)
        XCTAssertNil(try store.record(id).runtimeCapacity);XCTAssertEqual(try store.record(id).contextLimit,32768)
    }
    func testLMMetadataUsesLoadedInstanceNeverSupportedMaximumAndPreservesOriginPrefix()throws {
        let adapter=AILMStudioMetadataAdapter()
        XCTAssertEqual(try adapter.url(base:AICompatibleEndpoint.normalized("https://example.invalid/prefix/v1")).absoluteString,"https://example.invalid/prefix/api/v1/models")
        XCTAssertEqual(try adapter.loadedContext(nativeModels(8192),selected:"one"),8192)
        XCTAssertNil(try adapter.loadedContext(nativeModels(nil),selected:"one"))
        let multi:[[String:Any]]=[["id":"instance-a","config":["context_length":8192]],["id":"instance-b","config":["context_length":65536]]]
        XCTAssertNil(try adapter.loadedContext(nativeModels(nil,instances:multi),selected:"one"))
        XCTAssertEqual(try adapter.loadedContext(nativeModels(nil,instances:multi),selected:"instance-b"),65536)
        XCTAssertThrowsError(try adapter.loadedContext(Data("{\"data\":[]}".utf8),selected:"one"))
        XCTAssertThrowsError(try adapter.loadedContext(nativeModels(nil,instances:[["id":"one","config":["context_length":true]]]),selected:"one"))
    }
    func testOptionalMetadataFailureExplicitStandardAndUnloadedJITRemainUsable()async throws {
        for backend in AICompatibleBackend.allCases {
            let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),id=try store.addCompatible(baseURL:"https://example.invalid/prefix",key:"",context:32768,backend:backend)
            var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[])];row.modelID="one";try store.update(row)
            http.answer={_ in(Data("not native metadata".utf8),200)}
            let client=AICompatibleConnection(store:store,http:http)
            let fallback=try await client.prepareCapacity(id);XCTAssertEqual(fallback.context,32768)
            XCTAssertEqual(http.requests.count,backend == .standard ? 0 : 1);XCTAssertEqual(try store.record(id).compatibleBackend,backend)
        }
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),id=try store.addCompatible(baseURL:"https://example.invalid",key:"")
        var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[])];row.modelID="one";try store.update(row)
        var loaded=false
        http.answer={_ in(try self.nativeModels(loaded ? 65536 : nil),200)}
        let client=AICompatibleConnection(store:store,http:http)
        let before=try await client.prepareCapacity(id);XCTAssertEqual(before.context,8192)
        loaded=true // Simulated server-side JIT; no load API is called.
        let after=try await client.prepareCapacity(id);XCTAssertEqual(after.context,65536)
        XCTAssertEqual(http.requests.count,2);XCTAssertTrue(http.requests.allSatisfy{$0.httpMethod=="GET" && $0.url!.path=="/api/v1/models"})
        http.answer={_ in(Data(),503)}
        let unavailable=try await client.prepareCapacity(id,force:true);XCTAssertEqual(unavailable.context,8192)
    }
    func testMetadataCancellationWinsOverLateSuccessAndMakesNoInferenceRequest()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),id=try store.addCompatible(baseURL:"https://example.invalid",key:"")
        var held:CheckedContinuation<(Data,Int),Error>?
        http.answer={_ in try await withCheckedThrowingContinuation{held=$0}}
        let client=AICompatibleConnection(store:store,http:http),task=Task{try await client.prepareCapacity(id)}
        while held==nil{await Task.yield()}
        task.cancel();held?.resume(returning:(try nativeModels(65536),200));held=nil
        do{_ = try await task.value;XCTFail()}catch{XCTAssertTrue(error is CancellationError)}
        XCTAssertNil(try store.record(id).runtimeCapacity);XCTAssertEqual(http.requests.count,1)
    }
    func testContextDerivedOutputAndKnownOutputCeilingSharePlanningPolicy()throws {
        let s=try snapshot(),chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:s.quotes)
        var previous=0
        for context in [8192,32768,65536] {
            for mode in [AIAnalysisMode.people,.dialogue] {
                let p=try AIAnalysisPlanner.prompt(s,mode:mode,chunk:chunk,context:context)
                XCTAssertEqual(p.estimatedInputTokens+p.outputBudget+max(512,context/32),context)
                XCTAssertGreaterThan(p.outputBudget,2048)
            }
            let p=try AIAnalysisPlanner.prompt(s,mode:.people,chunk:chunk,context:context)
            XCTAssertGreaterThan(p.outputBudget,previous);previous=p.outputBudget
        }
        let capped=try AIAnalysisPlanner.prompt(s,mode:.people,chunk:chunk,context:65536,outputLimit:4096);XCTAssertEqual(capped.outputBudget,4096)
        let more=try AIAnalysisSnapshot(novelID:"n",chapter:1,content:text,people:people+(0..<20).map{.init(id:"long-\($0)",name:String(repeating:"長",count:50),speakerID:"")},ranges:s.quotes.map(\.range),protectedRanges:[])
        let base=try AIAnalysisPlanner.prompt(s,mode:.people,chunk:chunk,context:65536),large=try AIAnalysisPlanner.prompt(more,mode:.people,chunk:chunk,context:65536)
        XCTAssertGreaterThan(large.estimatedInputTokens,base.estimatedInputTokens);XCTAssertLessThan(large.outputBudget,base.outputBudget)
    }
    func testMockedDictionaryUsesFetchedCapacityAndLengthStopsWithoutRetryOrApply()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),id=try store.addCompatible(baseURL:"https://example.invalid",key:"")
        var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[])];row.modelID="one";try store.update(row)
        var length=false
        http.answer={request in
            if request.url!.path=="/api/v1/models"{return(try self.nativeModels(32768),200)}
            let content=length ? "" : "{\"people\":[{\"candidate_id\":\"p0\",\"name\":\"花子\",\"evidence\":\"花子は言った\"}]}"
            return(try JSONSerialization.data(withJSONObject:["model":"one","choices":[["finish_reason":length ? "length":"stop","message":["content":content,"reasoning_content":"synthetic unfinished reasoning"]]]]),200)
        }
        let client=try AIConfiguredAnalysisClient(store:store,id:id,chatGPT:AIChatGPTConnection(store:store,http:http,browser:AIConnectionTest.Browser()),compatible:AICompatibleConnection(store:store,http:http))
        var chosen:[AIEffectiveCapacity]=[]
        let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:client,capacityUpdate:{chosen.append($0)}){_,_ in};XCTAssertEqual(result.people.count,1);XCTAssertEqual(chosen.map(\.context),[32768])
        let body=try JSONSerialization.jsonObject(with:http.requests.last!.httpBody!) as! [String:Any]
        XCTAssertGreaterThan(try XCTUnwrap(body["max_tokens"] as? Int),8192)
        length=true;let count=http.requests.count
        do{_ = try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:client){_,_ in};XCTFail()}catch{XCTAssertEqual(error as? AIAnalysisError,.outputLimit)}
        XCTAssertEqual(http.requests.count,count+1)
        let metadataPolicy=AIURLSessionHTTP.metadataTimeoutPolicy
        let ordinaryModels=AIURLSessionHTTP.timeoutPolicy(for:URL(string:"https://example.invalid/prefix/api/v1/models")!)
        XCTAssertEqual(ordinaryModels.request,30);XCTAssertEqual(ordinaryModels.resource,90)
        XCTAssertEqual(metadataPolicy.request,3);XCTAssertEqual(metadataPolicy.resource,5)
    }
}


extension AIInferenceTest {
    func testMetadataReplyCannotLeakAcrossModelChangeAndUsesSameOrigin()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP()
        let id=try store.addCompatible(baseURL:"https://example.invalid/prefix",key:"SYNTHETIC_ONLY")
        var row=try store.record(id);row.models=[.init(id:"one",name:"One",efforts:[]),.init(id:"two",name:"Two",efforts:[])];row.selectModel("one");try store.update(row)
        var held:CheckedContinuation<(Data,Int),Error>?
        http.answer={_ in try await withCheckedThrowingContinuation{held=$0}}
        let client=AICompatibleConnection(store:store,http:http),task=Task{try await client.prepareCapacity(id)}
        while held==nil{await Task.yield()}
        row.selectModel("two");try store.update(row)
        held?.resume(returning:(try nativeModels(8192),200));held=nil
        do{_ = try await task.value;XCTFail()}catch{XCTAssertEqual(error as? AIAnalysisError,.stale)}
        XCTAssertNil(try store.record(id).runtimeCapacity)
        XCTAssertEqual(http.requests.map{$0.url!.absoluteString},["https://example.invalid/prefix/api/v1/models"])
        XCTAssertEqual(http.requests[0].value(forHTTPHeaderField:"Authorization"),"Bearer SYNTHETIC_ONLY")
    }
    func testChatGPTCapacityNeverProbesCompatibleMetadataAndSSEReasonIsPreserved()async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP(),id=try store.add(name:"Synthetic",clientID:nil)
        var row=try store.record(id);row.contextLimit=32768;try store.update(row)
        let configured=try AIConfiguredAnalysisClient(store:store,id:id,chatGPT:AIChatGPTConnection(store:store,http:http,browser:AIConnectionTest.Browser()),compatible:AICompatibleConnection(store:store,http:http))
        let capacity=try await configured.prepareCapacity(fallback:8192);XCTAssertEqual(capacity.context,32768);XCTAssertTrue(http.requests.isEmpty)
        var parser=AISSEBytes()
        let data=Data("data: {\"type\":\"response.incomplete\",\"response\":{\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}\n\n".utf8)
        XCTAssertThrowsError(try data.forEach{try parser.push($0)})
        XCTAssertEqual(parser.failureCode,"max_output_tokens")
    }
}


extension AIInferenceTest {
    func testOpenAIOriginsNeverReceiveLMNativeProbesEvenWhenExplicitlySelected()async throws {
        for backend in [AICompatibleBackend.automatic,.lmStudio] {
            let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),http=AIConnectionTest.HTTP()
            let id=try store.addCompatible(baseURL:"https://api.openai.com/v1",key:"",backend:backend)
            let client=AICompatibleConnection(store:store,http:http)
            let capacity=try await client.prepareCapacity(id)
            XCTAssertEqual(capacity.context,8192);XCTAssertTrue(http.requests.isEmpty)
            XCTAssertEqual(try store.record(id).compatibleBackend,backend)
        }
    }
}


extension AIInferenceTest {
    func testContextRejectionLowersTotalBudgetAsWellAsSplittingText()async throws {
        let client=Model();client.rejectOnce=true
        _ = try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.dialogue,context:32768,client:client){_,_ in}
        XCTAssertEqual(client.calls.count,3)
        XCTAssertLessThan(client.calls[1].estimatedInputTokens+client.calls[1].outputBudget,client.calls[0].estimatedInputTokens+client.calls[0].outputBudget)
    }
}


extension AIInferenceTest {
    func testManualContextFallbackExitKeepsInvalidPreviousValueAndAllowsEmptyDefault()throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),id=try store.add(name:"Synthetic",clientID:nil)
        store.saveContextFallbackDraft("32768",id:id);XCTAssertEqual(try store.record(id).effectiveCapacity().context,32768)
        store.saveContextFallbackDraft("bad",id:id);XCTAssertNotNil(store.capacitySaveNotice);XCTAssertEqual(try store.record(id).contextLimit,32768)
        store.saveContextFallbackDraft("",id:id);XCTAssertNil(store.capacitySaveNotice);XCTAssertNil(try store.record(id).contextLimit);XCTAssertEqual(try store.record(id).effectiveCapacity().context,65536)
    }
}


extension AIInferenceTest {
    func testApplyNoticeSeparatesNewPeopleAliasesAndAssignments() {
        let people=AIAnalysisApplyNotice.text(mode:.people,summary:.init(newPeople:3,aliases:3))
        XCTAssertTrue(people.contains("新しい人物を3人追加"));XCTAssertTrue(people.contains("別名を3件追加"))
        let dialogue=AIAnalysisApplyNotice.text(mode:.dialogue,summary:.init(assignments:23))
        XCTAssertTrue(dialogue.contains("割り当てを23件追加"));XCTAssertFalse(dialogue.contains("保存済みの割り当ては変更していません"))
        XCTAssertTrue(AIAnalysisApplyNotice.text(mode:.people,summary:.init()).contains("0人"))
    }
}



extension AIInferenceTest {
    func testAliasRulesTrimExactDedupCanonicalAndInvalidData() throws {
        XCTAssertEqual(try CharacterAliases.normalized(["  花ちゃん ","花ちゃん","花子","はな"],canonical:"花子"),["花ちゃん","はな"])
        for json in ["{}","[1]","[\"\"]","[\"a\\nb\"]",String(repeating:"x",count:32769)] {XCTAssertThrowsError(try CharacterAliases.decode(json,canonical:"花子"))}
        XCTAssertThrowsError(try CharacterAliases.normalized(Array(repeating:"a",count:101),canonical:"花子"))
        XCTAssertThrowsError(try CharacterAliases.name("  "))
        XCTAssertThrowsError(try CharacterAliases.encode((0..<100).map{String(repeating:"😀",count:98)+String($0)},canonical:"本人"))
    }
    func testAliasApplyAtomicCountsDedupPreservesIdentityAndLaterPrompts() throws {
        let db=try realm();try seed(db)
        let body="花ちゃんが言う。「こんにちは」花さんも言う。次郎が来た。"
        try db.write{RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:"synthetic-novel",chapterNumber:1,downloadDate:Date()))}
        let snapshot=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let proposals=[AIPersonProposal(id:"a",name:" 花ちゃん ",evidence:"花ちゃんが言う"),.init(id:"b",name:"花ちゃん",evidence:"花ちゃんが言う"),.init(id:"c",name:"花さん",evidence:"花さんも言う"),.init(id:"d",name:"次郎",evidence:"次郎が来た")]
        let person=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a"))
        try db.write {
            let summary=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snapshot,proposals:proposals,selected:["a","b","c","d"],mergeTargets:["a":"p-a","b":"p-a","c":"p-a"])
            XCTAssertEqual(summary,.init(newPeople:1,aliases:2,unchanged:1))
        }
        XCTAssertEqual(person.name,"花子");XCTAssertEqual(person.speakerID,"fixed-voice")
        XCTAssertEqual(try CharacterAliases.decode(person.aliasesJSON,canonical:person.name),["花ちゃん","花さん"])
        let fresh=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        for mode in [AIAnalysisMode.people,.dialogue] {
            let chunk=try XCTUnwrap(AIAnalysisPlanner.chunks(fresh,mode:mode,context:8192).first)
            let prompt=try AIAnalysisPlanner.prompt(fresh,mode:mode,chunk:chunk)
            let payload=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
            let dictionary=payload["dictionary"] as! [[String:Any]]
            XCTAssertEqual(dictionary.first{$0["id"] as? String == "p-a"}?["aliases"] as? [String],["花ちゃん","花さん"])
        }
        XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm:db,snapshot:snapshot))
    }
    func testAliasAmbiguityDeletedTargetAndInvalidCandidateAreNonDestructive() throws {
        let db=try realm();try seed(db)
        let snapshot=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let values=[AIPersonProposal(id:"a",name:"花子",evidence:"花子は言った"),.init(id:"b",name:"答えた",evidence:"太郎は答えた")]
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snapshot,proposals:values,selected:["a","b"],mergeTargets:["a":"p-b","b":"p-a"])})
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,2)
        XCTAssertTrue(db.objects(RealmManualDialoguePerson.self).allSatisfy{$0.aliasesJSON=="[]"})
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snapshot,proposals:values,selected:["a"],mergeTargets:["a":"deleted"])})
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snapshot,proposals:[.init(id:"a",name:"",evidence:"")],selected:["a"],mergeTargets:[:])})
    }
    func testAliasEditClearAndStaleProtectionPreserveVoiceAssignments() throws {
        let db=try realm();try seed(db)
        let person=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a"))
        let a=RealmManualDialogueAssignment();a.novelID=person.novelID;a.personID=person.id;a.kind="person";a.speakerID="manual"
        try db.write{db.add(a);try CharacterAliases.update(realm:db,id:person.id,expectedName:"花子",expectedAliases:"[]",name:"花子本人",aliases:["花子","花ちゃん","花ちゃん"])}
        XCTAssertEqual(person.name,"花子本人");XCTAssertEqual(person.speakerID,"fixed-voice");XCTAssertEqual(a.personID,"p-a");XCTAssertEqual(a.speakerID,"manual")
        XCTAssertThrowsError(try db.write{try CharacterAliases.update(realm:db,id:person.id,expectedName:"花子",expectedAliases:"[]",name:"上書き",aliases:[])})
        let expected=person.aliasesJSON
        try db.write{try CharacterAliases.update(realm:db,id:person.id,expectedName:person.name,expectedAliases:expected,name:person.name,aliases:[])}
        XCTAssertEqual(person.aliasesJSON,"[]");XCTAssertEqual(person.record["aliasesJSON"] as? String,"[]")
    }
    func testAliasesBackupOldNewCloudSerializationAndLocalCloudCopy() throws {
        let source=try realm(),copy=try realm(),restored=try realm()
        let person=RealmManualDialoguePerson();person.novelID="artificial";person.name="花子";person.speakerID="fixed-voice"
        try source.write{source.add(person)}
        try source.write{person.aliasesJSON=try CharacterAliases.encode(["花ちゃん"],canonical:person.name)}
        XCTAssertEqual(person.record["aliasesJSON"] as? String,person.aliasesJSON)
        try ManualDialogueStore.copy(from:source,to:copy)
        XCTAssertEqual(copy.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person.id)?.aliasesJSON,person.aliasesJSON)
        let backup=try ManualDialogueStore.export(realm:source)
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject:backup))
        try restored.write{try ManualDialogueStore.restore(realm:restored,data:backup)}
        let row=try XCTUnwrap(restored.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person.id))
        // Use valid UUID IDs for backup restore: source fixture p-a isn't a UUID.
        XCTAssertEqual(row.aliasesJSON,person.aliasesJSON)
    }
    func testRealSchema26FileMigrationPreservesPersonAndAssignment() throws {
        let bundle=Bundle(for:AIInferenceTest.self),source=try XCTUnwrap(bundle.url(forResource:"CharacterAliasesSchema26",withExtension:"fixture"))
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true);defer{try? FileManager.default.removeItem(at:folder)}
        let file=folder.appendingPathComponent("test.realm");try FileManager.default.copyItem(at:source,to:file)
        XCTAssertEqual(try schemaVersionAtURL(file),26)
        let config=Realm.Configuration(fileURL:file,schemaVersion:RealmUtil.currentSchemaVersion,migrationBlock:RealmUtil.MigrateFunc,objectTypes:[RealmManualDialoguePerson.self,RealmManualDialogueAssignment.self])
        try autoreleasepool {
            let db=try Realm(configuration:config),p=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).first)
            XCTAssertEqual(p.name,"旧人物");XCTAssertEqual(p.speakerID,"preserved-voice");XCTAssertEqual(p.aliasesJSON,"[]")
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).first?.personID,p.id)
            try db.write{p.aliasesJSON=try CharacterAliases.encode(["旧別名"],canonical:p.name)}
        }
        try autoreleasepool{let db=try Realm(configuration:config);XCTAssertEqual(try CharacterAliases.decode(db.objects(RealmManualDialoguePerson.self).first!.aliasesJSON,canonical:"旧人物"),["旧別名"])}
    }
}


extension AIInferenceTest {
    func testOldBackupMissingAliasesPreservesExistingAndMalformedDoesNotOverwrite() throws {
        let db=try realm(),person=RealmManualDialoguePerson();person.novelID="artificial";person.name="本人";person.speakerID="keep"
        person.aliasesJSON=try CharacterAliases.encode(["別名"],canonical:person.name)
        try db.write{db.add(person)}
        var old:[String:Any]=["id":person.id,"novelID":person.novelID,"name":person.name,"speakerID":person.speakerID,"updatedDate":NiftyUtility.Date2ISO8601String(date:Date().addingTimeInterval(5))]
        try db.write{try ManualDialogueStore.restore(realm:db,data:["people":[old]])}
        XCTAssertEqual(try CharacterAliases.decode(person.aliasesJSON,canonical:person.name),["別名"])
        let fresh=try realm();try fresh.write{try ManualDialogueStore.restore(realm:fresh,data:["people":[old]])}
        XCTAssertEqual(fresh.objects(RealmManualDialoguePerson.self).first?.aliasesJSON,"[]")
        old["aliasesJSON"]="broken";old["name"]="変更しない"
        try db.write{try ManualDialogueStore.restore(realm:db,data:["people":[old]])}
        XCTAssertEqual(person.name,"本人")
        old["aliasesJSON"]="[]";old["name"]="本人"
        try db.write{try ManualDialogueStore.restore(realm:db,data:["people":[old]])}
        XCTAssertEqual(person.aliasesJSON,"[]")
    }
    func testAliasOnlyDictionaryChangeInvalidatesPendingPreviewAndUnknownDTOHasEmptyAliases() throws {
        let db=try realm();try seed(db)
        let old=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        try db.write{db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")!.aliasesJSON="[\"別名\"]"}
        XCTAssertThrowsError(try AIAnalysisRealmStore.validate(realm:db,snapshot:old))
        let data=Data("{\"id\":\"p\",\"name\":\"人\",\"speakerID\":\"voice\"}".utf8)
        XCTAssertEqual(try JSONDecoder().decode(AIAnalysisPerson.self,from:data).aliases,[])
        XCTAssertTrue(AIChatGPTConnection.errorMessage(CharacterAliasError.ambiguous("別名")).contains("別の人物"))
    }
}


extension AIInferenceTest {
    func reviewSnapshot(_ text:String="前😀｜花子《はなこ》。「一😀\n二」「隣」「不明」後。",protectedFirst:Bool=true)throws->AIAnalysisSnapshot {
        let ranges=ManualDialogueDetector.candidates(text).map(\.range)
        return try .init(novelID:"artificial-review",chapter:1,content:text,people:people,ranges:ranges,protectedRanges:protectedFirst ? Set(ranges.prefix(1)) : [],existingSpeakers:protectedFirst ? [ranges[0]:.init(key:"person:p-a",name:"花子")] : [:])
    }
    func testFullContextDisplayPreservesOriginalUTF16EmojiRubyAdjacentAndMultiline()throws {
        let snapshot=try reviewSnapshot();XCTAssertEqual(snapshot.quotes.count,3)
        let proposals=snapshot.quotes.enumerated().map{AIQuoteProposal(id:$0.element.id,personID:$0.offset==2 ? nil : "p-a")}
        let doc=try AIQuoteReviewDocument(snapshot:snapshot,proposals:proposals,selected:[])
        XCTAssertEqual(doc.reconstructedSource,snapshot.content);XCTAssertEqual(doc.source,snapshot.content)
        for entry in doc.entries {
            XCTAssertEqual((snapshot.content as NSString).substring(with:entry.sourceRange),(doc.text as NSString).substring(with:entry.bodyRange))
            XCTAssertNotEqual(entry.sourceRange.location,entry.bodyRange.location)
        }
        XCTAssertNil(doc.entries[0].editRange);XCTAssertFalse(doc.entries[0].selectable)
        XCTAssertNotNil(doc.entries[2].editRange);XCTAssertFalse(doc.entries[2].selectable)
        XCTAssertTrue(doc.toggling(doc.entries[0].id,selected:[]).isEmpty);XCTAssertTrue(doc.toggling(doc.entries[2].id,selected:[]).isEmpty)
    }
    func testReviewCorrectionsStayDraftAndAcceptanceDoesNotChangeIdentityColor()throws {
        let snapshot=try reviewSnapshot(),original=snapshot.quotes.map{AIQuoteProposal(id:$0.id,personID:nil)}
        var draft=AIDialogueReviewDraft()
        XCTAssertThrowsError(try draft.correct(quoteID:snapshot.quotes[0].id,personID:"p-b",snapshot:snapshot))
        XCTAssertThrowsError(try draft.correct(quoteID:snapshot.quotes[1].id,personID:"missing",snapshot:snapshot))
        try draft.correct(quoteID:snapshot.quotes[1].id,personID:"p-a",snapshot:snapshot)
        try draft.correct(quoteID:snapshot.quotes[2].id,personID:"p-b",snapshot:snapshot)
        let doc=try AIQuoteReviewDocument(snapshot:snapshot,proposals:draft.effective(original),selected:draft.selected,correctedIDs:Set(draft.corrections.keys))
        XCTAssertEqual(doc.entries[0].speakerKey,doc.entries[1].speakerKey);XCTAssertNotEqual(doc.entries[1].speakerKey,doc.entries[2].speakerKey)
        XCTAssertTrue(doc.entries[1].caption.contains("訂正済み"));XCTAssertTrue(original.allSatisfy{$0.personID==nil})
        let keys=Set(doc.entries.compactMap(\.speakerKey)),slots=ManualDialogueVisualStyle.slots(keys:keys,preserving:["person:p-a":4])
        draft.toggle(doc.entries[1].id,document:doc)
        let toggled=try AIQuoteReviewDocument(snapshot:snapshot,proposals:draft.effective(original),selected:draft.selected,correctedIDs:Set(draft.corrections.keys))
        XCTAssertFalse(toggled.entries[1].accepted);XCTAssertEqual(doc.entries.map(\.speakerKey),toggled.entries.map(\.speakerKey))
        XCTAssertEqual(slots["person:p-a"],4)
        for style in [UIUserInterfaceStyle.light,.dark] {
            let traits=UITraitCollection(userInterfaceStyle:style)
            for key in keys{let colors=ManualDialogueVisualStyle.colors(slot:slots[key],status:"person",background:.systemBackground,foreground:.label,traits:traits);XCTAssertGreaterThanOrEqual(ManualDialogueVisualStyle.contrast(colors.text,colors.fill,traits:traits),4.5)}
        }
    }
    func testCorrectedApplyUsesSourceRangesAndProtectsExistingManualAssignment()throws {
        let db=try realm();try seed(db)
        let initial=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let manual=RealmManualDialogueAssignment();manual.novelID=initial.novelID;manual.chapterNumber=1;manual.contentHash=initial.hash;manual.location=initial.quotes[0].range.location;manual.length=initial.quotes[0].range.length;manual.kind="person";manual.personID="p-a"
        try db.write{db.add(manual)}
        let snapshot=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1)
        let original=snapshot.quotes.map{AIQuoteProposal(id:$0.id,personID:nil)};var draft=AIDialogueReviewDraft()
        try draft.correct(quoteID:snapshot.quotes[1].id,personID:"p-b",snapshot:snapshot)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1,"editing is only a draft")
        let doc=try AIQuoteReviewDocument(snapshot:snapshot,proposals:draft.effective(original),selected:draft.selected,correctedIDs:Set(draft.corrections.keys))
        XCTAssertEqual(doc.entries[0].speakerKey,"person:p-a")
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:snapshot,proposals:draft.effective(original),selected:draft.selected),1)}
        let saved=try XCTUnwrap(FixedChapterDialogueAssignments.rows(db,novelID:snapshot.novelID,chapter:snapshot.chapter).first{$0.id != manual.id})
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        XCTAssertEqual(saved.location,snapshot.quotes[1].range.location);XCTAssertEqual(saved.length,snapshot.quotes[1].range.length);XCTAssertEqual(saved.personID,"p-b")
        XCTAssertNotEqual(saved.location,doc.entries[1].bodyRange.location);XCTAssertEqual(manual.personID,"p-a")
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")?.speakerID,"fixed-voice")
        try db.write{db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-b")!.isDeleted=true}
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:snapshot,proposals:draft.effective(original),selected:draft.selected)})
    }
    func testDisclosureCountsActualDictionaryAndDoesNotClaimSpeakerPayload()throws {
        let s=try reviewSnapshot(protectedFirst:false)
        let prompt=try AIAnalysisPlanner.prompt(s,mode:.dialogue,chunk:AIAnalysisPlanner.chunks(s,mode:.dialogue,context:8192)[0])
        let payload=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
        let summary=AIAnalysisDisclosure.summary(s,mode:.dialogue)
        XCTAssertTrue(summary.contains("人物辞書（\((payload["dictionary"] as! [[String:Any]]).count)人"));XCTAssertTrue(summary.contains("\(s.content.count)文字"));XCTAssertTrue(summary.contains("セリフ（3件）"))
        XCTAssertFalse(summary.contains("話者リスト"));XCTAssertFalse(AIAnalysisDisclosure.summary(s,mode:.people).contains("セリフ（"))
        XCTAssertNil(payload["speakers"])
    }
}


extension AIInferenceTest {
    func testCompletedReviewAtomicRoundTripEditsCorruptionAndDiscard()throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIDialogueReviewStore(directory:dir),s=try snapshot()
        var saved=AISavedDialogueReview(snapshot:s,result:.init(quotes:s.quotes.map{.init(id:$0.id,personID:"p-a")}),draft:.init(),connectionID:"synthetic",identityHash:"nonsecret-hash")
        try store.save(saved)
        try saved.draft.correct(quoteID:s.quotes[1].id,personID:"p-b",snapshot:s);try store.save(saved)
        let reopened=try XCTUnwrap(AIDialogueReviewStore(directory:dir).load(s.novelID,s.chapter))
        XCTAssertEqual(reopened.snapshot,s);XCTAssertEqual(reopened.draft,saved.draft)
        XCTAssertEqual(reopened.draft.effective(reopened.result.quotes)[1].personID,"p-b")
        let file=try XCTUnwrap(FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).first)
        XCTAssertTrue(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try Data("broken".utf8).write(to:file);XCTAssertThrowsError(try store.load(s.novelID,s.chapter));XCTAssertTrue(FileManager.default.fileExists(atPath:file.path))
        try store.discard(s.novelID,s.chapter);XCTAssertNil(try store.load(s.novelID,s.chapter))
    }
    func testReviewSaveFailureNeverPresentsSuccessfulResult()async throws {
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to:file);defer{try? FileManager.default.removeItem(at:file)}
        let storage=AIDialogueReviewStore(directory:file),s=try snapshot(),session=AIAnalysisSession()
        session.start(snapshot:s,mode:.dialogue,context:32768,client:Model(),identity:"synthetic",beforePresent:{result in
            try storage.save(.init(snapshot:s,result:result,draft:.init(),connectionID:"fake",identityHash:"hash"))
        })
        while session.running{await Task.yield()}
        XCTAssertNil(session.result);XCTAssertNotNil(session.message)
    }
    func testSavedApplyPlanRecognizesCommittedTransactionAndProtectsManualData()throws {
        let db=try realm();try seed(db)
        let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let proposals=s.quotes.map{AIQuoteProposal(id:$0.id,personID:"p-a")},selected=Set([s.quotes[0].id]),ids=[s.quotes[0].id:UUID().uuidString]
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:selected,assignmentIDs:ids),1)}
        // Simulates termination after the Realm commit and before JSON cleanup.
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:proposals,selected:selected,assignmentIDs:ids),1)}
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:s.novelID,chapter:1).count,1)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,0)
        let changed=proposals.map{AIQuoteProposal(id:$0.id,personID:"p-b")}
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:s,proposals:changed,selected:selected,assignmentIDs:ids)})
        XCTAssertEqual(FixedChapterDialogueAssignments.rows(db,novelID:s.novelID,chapter:1).first?.personID,"p-a")
    }
}


extension AIInferenceTest {
    func testSavedReviewRetainsOldBodyAndRejectsUnknownVersionWithoutDeleting()throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let store=AIDialogueReviewStore(directory:dir),old=try snapshot()
        var saved=AISavedDialogueReview(snapshot:old,result:.init(quotes:old.quotes.map{.init(id:$0.id,personID:"p-a")}),draft:.init(),connectionID:"fake",identityHash:"hash")
        try store.save(saved)
        let changed=try snapshot(text+"本文変更")
        XCTAssertNotEqual(try store.load(old.novelID,old.chapter)?.snapshot.hash,changed.hash)
        XCTAssertEqual(try store.load(old.novelID,old.chapter)?.snapshot.content,text)
        saved.version=99;try store.save(saved)
        XCTAssertThrowsError(try store.load(old.novelID,old.chapter))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).count,1)
    }
    func testCompletedResultIsPersistedBeforePresentationAndNoAutomaticRequestOnRestore()async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let storage=AIDialogueReviewStore(directory:dir),s=try snapshot(),session=AIAnalysisSession(),model=Model()
        session.start(snapshot:s,mode:.dialogue,context:32768,client:model,identity:"fake",beforePresent:{result in
            XCTAssertNil(session.result)
            try storage.save(.init(snapshot:s,result:result,draft:.init(),connectionID:"fake",identityHash:"hash"))
        })
        while session.running{await Task.yield()}
        let saved=try XCTUnwrap(storage.load(s.novelID,s.chapter));XCTAssertEqual(session.result,saved.result)
        let restored=AIAnalysisSession();restored.restore(saved.result,identity:"fake")
        XCTAssertEqual(restored.result,saved.result);XCTAssertFalse(restored.running);XCTAssertEqual(model.calls.count,1)
    }
}


extension AIInferenceTest {
    func testPeopleReviewSavesActionsAndResumesFirstPageFromAnotherEntryChapter()throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let s=try snapshot(),storage=AIDialogueReviewStore(directory:dir)
        let proposals=[AIPersonProposal(id:"new",name:"言った",evidence:"花子は言った"),.init(id:"alias",name:"答えた",evidence:"太郎は答えた")]
        let saved=AISavedDialogueReview(snapshot:s,mode:.people,mergeTargets:["new":"new","alias":"p-b"],result:.init(people:proposals),draft:.init(),connectionID:"fake",identityHash:"hash")
        try storage.save(saved)
        let reopened=try XCTUnwrap(storage.load(s.novelID,99,mode:.people))
        XCTAssertEqual(reopened.snapshot.chapter,1);XCTAssertEqual(reopened.mergeTargets,saved.mergeTargets)
        XCTAssertNil(try storage.load(s.novelID,1))
        try storage.discard(s.novelID,99,mode:.people);XCTAssertNil(try storage.load(s.novelID,1,mode:.people))
    }
    func testPeopleApplyPlanPreventsDuplicatePeopleAndAliasesAfterCommittedRestart()throws {
        let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let proposals=[AIPersonProposal(id:"new",name:"言った",evidence:"花子は言った"),.init(id:"alias",name:"答えた",evidence:"太郎は答えた")]
        let selected:Set<String>=["new","alias"],merge=["alias":"p-a"],plan=try AIAnalysisRealmStore.peoplePlan(snapshot:s,proposals:proposals,selected:selected,mergeTargets:merge)
        try db.write{let first=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:s,proposals:proposals,selected:selected,mergeTargets:merge,plan:plan);XCTAssertEqual(first.newPeople,1);XCTAssertEqual(first.aliases,1)}
        try db.write{let again=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:s,proposals:proposals,selected:selected,mergeTargets:merge,plan:plan);XCTAssertEqual(again.newPeople,0);XCTAssertEqual(again.aliases,0)}
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,3)
        XCTAssertEqual(try CharacterAliases.decode(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"p-a")!.aliasesJSON,canonical:"花子"),["答えた"])
    }
    func testDialogueAcceptsAddedPeopleAndRejectsExistingEditsOrDeletion()throws {
        let old=try snapshot(),added=AIAnalysisPerson(id:"new-person",name:"三郎",speakerID:"")
        let current=try AIAnalysisSnapshot(novelID:old.novelID,chapter:1,content:text,people:people+[added],ranges:old.quotes.map(\.range),protectedRanges:[])
        let refreshed=try old.includingAddedPeople(from:current);XCTAssertTrue(refreshed.people.contains(added))
        var draft=AIDialogueReviewDraft();try draft.correct(quoteID:old.quotes[1].id,personID:added.id,snapshot:refreshed)
        XCTAssertEqual(draft.corrections[old.quotes[1].id],added.id)
        let edited=try AIAnalysisSnapshot(novelID:old.novelID,chapter:1,content:text,people:[.init(id:"p-a",name:"名前変更",speakerID:"fixed-voice"),people[1]],ranges:old.quotes.map(\.range),protectedRanges:[])
        XCTAssertThrowsError(try old.includingAddedPeople(from:edited))
        let deleted=try AIAnalysisSnapshot(novelID:old.novelID,chapter:1,content:text,people:[people[0]],ranges:old.quotes.map(\.range),protectedRanges:[])
        XCTAssertThrowsError(try old.includingAddedPeople(from:deleted))
    }
    func testChatGPTUnknownContextUsesClearlyLabelled65536OnlyWithoutManualValue()throws {
        let storage=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),id=try storage.add(name:"Synthetic",clientID:nil)
        var row=try storage.record(id)
        XCTAssertEqual(row.effectiveCapacity().context,65536);XCTAssertTrue(row.effectiveCapacity().source.contains("保証上限ではありません"))
        row.contextLimit=8192;try storage.update(row);XCTAssertEqual(try storage.record(id).effectiveCapacity().context,8192)
        row.contextLimit=32768;try storage.update(row);XCTAssertEqual(try storage.record(id).effectiveCapacity().context,32768)
        let compatible=try storage.addCompatible(baseURL:"http://localhost:1234",key:"")
        XCTAssertEqual(try storage.record(compatible).effectiveCapacity().context,8192)
    }
}


extension AIInferenceTest {
    func testResponseFailureKindsAndBoundedLocalLogs()throws {
        let s=try snapshot(),chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:s.quotes)
        XCTAssertThrowsError(try AIAnalysisParser.parse("not json",snapshot:s,mode:.dialogue,chunk:chunk,sequence:0)){XCTAssertEqual(($0 as? AIResponseValidationError)?.reason,"json-syntax")}
        XCTAssertThrowsError(try AIAnalysisParser.parse("{\"assignments\":[]}",snapshot:s,mode:.dialogue,chunk:chunk,sequence:0)){XCTAssertEqual(($0 as? AIResponseValidationError)?.reason,"quote-count")}
        let rows=s.quotes.map{["quote_id":$0.id,"person_id":"missing-person"]}
        XCTAssertThrowsError(try AIAnalysisParser.parse(json(["assignments":rows]),snapshot:s,mode:.dialogue,chunk:chunk,sequence:0)){XCTAssertEqual(($0 as? AIResponseValidationError)?.reason,"person-id")}
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("records.json")
        defer{try? FileManager.default.removeItem(at:file.deletingLastPathComponent())}
        let log=AIResponseLogStore(file:file,responseRecording:{_ in true})
        for i in 0..<9{XCTAssertNotNil(log.record(model:"synthetic-model",reason:"json-syntax",response:String(repeating:"あ\n",count:500000)+String(i)))}
        let saved=try log.load();XCTAssertEqual(saved.count,9);XCTAssertTrue(saved.allSatisfy{$0.truncated && $0.response.utf8.count<=AIResponseLogStore.responseLimit})
        for record in saved{XCTAssertLessThanOrEqual(try JSONEncoder().encode(record).count,AIResponseLogStore.recordLimit)}
        XCTAssertLessThanOrEqual(try Data(contentsOf:file).count,AIResponseLogStore.totalLimit)
        XCTAssertTrue(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try log.clear();XCTAssertTrue(try log.load().isEmpty)
        XCTAssertThrowsError(try AICompatibleConnection.checkHTTP(Data(),status:429)){XCTAssertEqual($0 as? AIAnalysisError,.quota)}
        XCTAssertThrowsError(try AICompatibleConnection.checkHTTP(Data(),status:401)){XCTAssertEqual($0 as? AIAnalysisError,.authentication)}
    }
    func testRefusalStreamIsDistinctAndNeverParsedAsAnswer()throws {
        let stream="data: {\"type\":\"response.refusal.delta\",\"delta\":\"Synthetic refusal\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
        var parser=AISSEBytes();for byte in stream.utf8{try parser.push(byte)}
        XCTAssertThrowsError(try parser.finish()){XCTAssertEqual($0 as? AIAnalysisError,.refusal)}
        XCTAssertEqual(parser.refusalText,"Synthetic refusal");XCTAssertTrue(parser.outputText.isEmpty)
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIConnectionError.sse_missing_completed).contains("ストリーム"))
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIConnectionError.sse_invalid_json).contains("形式"))
    }
    func testExactPersonMatchIsConservativeAndSorted() {
        let values=[AIAnalysisPerson(id:"b",name:"ゼルギス",speakerID:""),.init(id:"a",name:"アリス",speakerID:"",aliases:["姫"])]
        XCTAssertEqual(AIPersonMatching.exact("姫",in:values).map(\.id),["a"])
        XCTAssertTrue(AIPersonMatching.exact("魔王ゼルギス",in:values).isEmpty)
        XCTAssertEqual(AIPersonMatching.sorted(values).map(\.id),["a","b"])
        XCTAssertEqual(AIPersonMatching.exact("姫",in:values+[.init(id:"c",name:"姫",speakerID:"")]).count,2)
    }
    func testSinglePageManualPreparationSkipsOtherPagesWithoutChangingCurrentRecords()throws {
        let db=try realm();try seed(db)
        try db.write {for page in 1...200 {for index in 0..<20 {
            let a=RealmManualDialogueAssignment();a.novelID="synthetic-novel";a.chapterNumber=page;a.contentHash=ManualDialogueDetector.hash(text);a.location=index;a.length=1;a.kind="normal";db.add(a)
        }}}
        let start=ProcessInfo.processInfo.systemUptime
        let all=ManualDialogueSettings.load(realm:db,novelID:"synthetic-novel",cache:StoryTextClassifier.SpeakerSettingCache())
        let middle=ProcessInfo.processInfo.systemUptime
        let page=ManualDialogueSettings.load(realm:db,novelID:"synthetic-novel",cache:StoryTextClassifier.SpeakerSettingCache(),page:1)
        let end=ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(all.byPage.count,200);XCTAssertEqual(page.byPage.count,1)
        XCTAssertEqual(all.byPage[1]?.map(\.id),page.byPage[1]?.map(\.id))
        print("SYNTHETIC_READER_PREPARATION fullRows=4000 pageRows=20 fullMs=\((middle-start)*1000) pageMs=\((end-middle)*1000)")
    }
}


extension AIInferenceTest {
    final class InvalidReply:AITextCompleting {
        var diagnosticModel:String{"synthetic-bad-reply"}
        func complete(_ prompt:AIAnalysisPrompt)async throws->String {"not JSON"}
    }
    func testInvalidReplyIsLinkedToLocalRecordAndSuccessDoesNotRecord()async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let log=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true}),s=try snapshot()
        do{_ = try await AIAnalysisRunner.run(snapshot:s,mode:.dialogue,context:8192,client:InvalidReply(),failureLog:log){_,_ in};XCTFail()}
        catch let failure as AIResponseValidationError {
            let record=try XCTUnwrap(log.load().first);XCTAssertEqual(failure.logID,record.id);XCTAssertEqual(record.response,"not JSON");XCTAssertEqual(record.sourceHash,s.hash);XCTAssertNotNil(record.range)
        }
        _ = try await AIAnalysisRunner.run(snapshot:s,mode:.dialogue,context:8192,client:Model(),failureLog:log){_,_ in}
        XCTAssertEqual(try log.load().count,1)
    }
    func testPreviouslySavedExactNameCannotCreateDuplicateOnApply()throws {
        let db=try realm();try seed(db);let s=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let proposals=[AIPersonProposal(id:"old-draft",name:"花子",evidence:"花子は言った")],selected:Set<String>=["old-draft"]
        let plan=try AIAnalysisRealmStore.peoplePlan(snapshot:s,proposals:proposals,selected:selected,mergeTargets:[:])
        XCTAssertTrue(plan.newIDs.isEmpty)
        try db.write{let result=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:s,proposals:proposals,selected:selected,mergeTargets:[:],plan:plan);XCTAssertEqual(result.newPeople,0)}
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,2)
    }
}


extension AIInferenceTest {
    func testEvidenceFiltersOnlyInvalidRowsAndPreservesOriginalOrder() throws {
        let page = try snapshot(), chunk = AIAnalysisChunk(range: NSRange(location: 0, length: text.utf16.count), targets: [])
        let rows = [["candidate_id":"a","name":"花子","evidence":"花子は言った"],
                    ["candidate_id":"bad","name":"太郎","evidence":"花子は言った"],
                    ["candidate_id":"outside","name":"花子","evidence":"花子は言いました"],
                    ["candidate_id":"b","name":"太郎","evidence":"太郎は答えた"]]
        let result = try AIAnalysisParser.parse(json(["people":rows]), snapshot:page, mode:.people, chunk:chunk, sequence:7)
        XCTAssertEqual(result.people.map(\.id), ["7-a", "7-b"])
        XCTAssertEqual(result.people.map(\.name), ["花子", "太郎"])
        let small = AIAnalysisChunk(range:(text as NSString).range(of:"花子は言った"),targets:[])
        XCTAssertEqual(try AIAnalysisParser.parse(json(["people":rows]),snapshot:page,mode:.people,chunk:small,sequence:0).people.map(\.name), ["花子"])
    }

    func testResponseLogConnectionBindingAndLegacyClearAreIndependent()throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:dir)}
        let log=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true}),a=UUID().uuidString,b=UUID().uuidString
        log.record(model:"same-model",reason:"evidence",response:"synthetic A",connectionID:a,details:["candidateID":"p5","failureCondition":"evidence_not_in_source","evidence":"問題の引用。","evidenceInChunk":"false"])
        log.record(model:"same-model",reason:"evidence",response:"synthetic B",connectionID:b)
        log.record(model:"same-model",reason:"evidence",response:"synthetic legacy")
        let records=try log.load();XCTAssertEqual(records.filter{$0.connectionID==a}.count,1);XCTAssertEqual(records.filter{$0.connectionID==nil}.count,1)
        XCTAssertTrue(records.first(where:{$0.connectionID==a})!.display.contains(a));XCTAssertTrue(records.first(where:{$0.connectionID==nil})!.display.contains("接続先不明"))
        XCTAssertEqual(records.first?.details?["candidateID"],"p5")
        XCTAssertTrue(records.first!.display.contains("候補ID: p5"));XCTAssertTrue(records.first!.display.contains("失敗条件: evidence_not_in_source"));XCTAssertTrue(records.first!.display.contains("問題の引用:\n問題の引用。"))
        try log.clear(connectionID:a);XCTAssertEqual(try log.load().count,2);XCTAssertTrue(try log.load().contains{$0.connectionID==b})
        try log.clear(connectionID:nil);XCTAssertEqual(try log.load().map(\.connectionID),[b])
        var old=try JSONSerialization.jsonObject(with:JSONEncoder().encode(records[0])) as! [String:Any];old.removeValue(forKey:"connectionID");old.removeValue(forKey:"details")
        let decoded=try JSONDecoder().decode(AIResponseLog.self,from:JSONSerialization.data(withJSONObject:old));XCTAssertNil(decoded.connectionID);XCTAssertNil(decoded.details)
    }
    func testDialogueAvailabilityAndUnresolvedCountDoNotDoubleCount()throws {
        let s=try snapshot(),first=s.quotes[0].range
        XCTAssertNil(s.dialogueUnavailableMessage)
        let protected=try snapshot(protected:[first]),progress=protected.reviewProgress(selected:[s.quotes[0].id,s.quotes[1].id])
        XCTAssertEqual(progress.protected,1);XCTAssertEqual(progress.accepted,1);XCTAssertEqual(progress.unresolved,1)
        let all=try snapshot(protected:Set(s.quotes.map(\.range)));XCTAssertTrue(all.dialogueUnavailableMessage!.contains("すべて割り当て済み"));XCTAssertEqual(all.reviewProgress(selected:[]).unresolved,0)
        let none=try AIAnalysisSnapshot(novelID:"empty",chapter:1,content:"地の文だけ",people:[],ranges:[],protectedRanges:[])
        XCTAssertTrue(none.dialogueUnavailableMessage!.contains("セリフはありません"));XCTAssertEqual(none.reviewProgress(selected:[]).unresolved,0)
        // Unknown/unaccepted suggestions and a correction deselected later remain unresolved.
        XCTAssertEqual(protected.reviewProgress(selected:[]).unresolved,2)
    }
    func testApplyNoticeContainsOnlyCountsWithoutOldSafeguardSentence() {
        let dialogue=AIAnalysisApplyNotice.text(mode:.dialogue,summary:.init(assignments:2)),people=AIAnalysisApplyNotice.text(mode:.people,summary:.init(newPeople:1,aliases:2))
        XCTAssertEqual(dialogue,"セリフの割り当てを2件追加しました。")
        XCTAssertFalse(people.contains("既存"));XCTAssertTrue(people.contains("1人"));XCTAssertTrue(people.contains("2件"))
    }
}


extension AIInferenceTest {
    func testInventedClosingBracketCandidatesAreIgnored() throws {
        let body="「ボレルとガット、あとアルとレイにも出席するように言ってください。アルとレイは兵士達と共に周辺の見回りに出ているはずです。昼前には戻るでしょう」"
        let page=try AIAnalysisSnapshot(novelID:"synthetic",chapter:1,content:body,people:[],ranges:[],protectedRanges:[])
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:body.utf16.count),targets:[])
        for name in ["アル", "レイ"] {
            let reply=try json(["people":[["candidate_id":"p","name":name,"evidence":"「ボレルとガット、あとアルとレイにも出席するように言ってください。」"]]])
            XCTAssertTrue(try AIAnalysisParser.parse(reply,snapshot:page,mode:.people,chunk:chunk,sequence:0).people.isEmpty)
        }
    }

}


extension AIInferenceTest {
    final class RedactedEvidenceReply:AITextCompleting {
        let response:String
        let diagnosticConnectionID:String?=UUID().uuidString
        var diagnosticModel:String{"apple-pcc"}
        var recordsResponseBody:Bool{false}
        init(_ response:String){self.response=response}
        func complete(_ prompt:AIAnalysisPrompt)async throws->String{response}
    }
    func testAllEvidenceMismatchesRemainEmptyWithNonfatalPCCDiagnostics() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let log=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true})
        for rows in [[], [["candidate_id":"p","name":"太郎","evidence":"花子は言った"]], [["candidate_id":"p","name":"花子","evidence":"花子は言いました"]]] as [[[String:String]]] {
            try log.clear()
            let client=RedactedEvidenceReply(try json(["people":rows]))
            let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:client,failureLog:log){_,_ in}
            XCTAssertTrue(result.people.isEmpty); XCTAssertEqual(try log.load().count, rows.isEmpty ? 0 : 1)
        }
    }

    func testPCCSafeDiagnosticsRejectUntrustedMetadataAndPreserveChunkCondition() throws {
        let page=try snapshot(),evidence="太郎は答えた"
        let chunk=AIAnalysisChunk(range:(page.content as NSString).range(of:"花子は言った"),targets:[])
        let answer=try json(["people":[["candidate_id":"private","name":"太郎","evidence":evidence]]])
        XCTAssertTrue(try AIAnalysisParser.parse(answer,snapshot:page,mode:.people,chunk:chunk,sequence:0).people.isEmpty)
        // Historical metadata still loads and is redacted safely.
        let historical=AIResponseValidationError(reason:"evidence",details:["failureCondition":"evidence_outside_chunk","nameInEvidence":"true","evidenceInChunk":"false","evidenceInPage":"true"])
        XCTAssertEqual(historical.privacySafeDetails(responseBytes:answer.utf8.count)["failureCondition"],"evidence_outside_chunk")
        let hostile=AIResponseValidationError(reason:"evidence",details:["candidateID":"SYNTHETIC_SECRET","evidence":"SYNTHETIC_SECRET","failureCondition":"SYNTHETIC_SECRET","nameInEvidence":"SYNTHETIC_SECRET","nameCharacters":"SYNTHETIC_SECRET"])
        XCTAssertEqual(hostile.privacySafeDetails(responseBytes:12),["body":"omitted for PCC","responseBytes":"12"])
    }
    func testExactEvidencePromptAndShortLiteralQuoteRemainValid() throws {
        let page=try snapshot(),chunk=AIAnalysisChunk(range:NSRange(location:0,length:page.content.utf16.count),targets:[])
        let prompt=try AIAnalysisPlanner.prompt(page,mode:.people,chunk:chunk,context:8192)
        XCTAssertTrue(prompt.system.contains("連続した文字列をそのままコピー"))
        XCTAssertTrue(prompt.system.contains("かぎ括弧・空白・改行"))
        let answer=try json(["people":[["candidate_id":"p0","name":"花子","evidence":"花子は言った"]]])
        XCTAssertEqual(try AIAnalysisParser.parse(answer,snapshot:page,mode:.people,chunk:chunk,sequence:0).people.count,1)
        let unsolicited:[String:Any]=["candidate_id":"p0","name":"花子","evidence":"花子は言った","voice_candidate_id":"not-sent","voice_reason":42]
        let accepted=try AIAnalysisParser.parseWithDiagnostics(json(["people":[unsolicited]]),snapshot:page,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(accepted.result.people.count,1);XCTAssertNil(accepted.result.people.first?.selectedVoice)
        XCTAssertTrue(accepted.voiceRejections.isEmpty)
    }
}


extension AIInferenceTest {
    func testThreeCandidateReplyKeepsValidCandidatesWhenThirdEvidenceOmitsItsName() async throws {
        let body="花子は言った。太郎は答えた。赤い帽子の子が来た。「その子は笑っていた」"
        let page=try AIAnalysisSnapshot(novelID:"synthetic-three-candidates",chapter:1,content:body,people:[],ranges:[],protectedRanges:[])
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:body.utf16.count),targets:[])
        var rows:[[String:String]]=[
            ["candidate_id":"p0","name":"花子","evidence":"花子は言った。"],
            ["candidate_id":"p1","name":"太郎","evidence":"太郎は答えた。"],
            ["candidate_id":"p2","name":"赤い帽子の子","evidence":"「その子は笑っていた」"]
        ]
        let answer=try json(["people":rows])
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true})
        let result = try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:RedactedEvidenceReply(answer),failureLog:logs){_,_ in}
        XCTAssertEqual(result.people.map(\.name), ["花子", "太郎"])
        XCTAssertEqual(try logs.load().count,1)
        rows[2]["evidence"]="赤い帽子の子が来た。"
        XCTAssertEqual(try AIAnalysisParser.parse(json(["people":rows]),snapshot:page,mode:.people,chunk:chunk,sequence:0).people.count,3)
    }
}


extension AIInferenceTest {
    func testFailureGuidanceUsesObservedEvidenceConditionWithoutClaimingNameScarcity() {
        let failure=AIAnalysisFailure.make(AIResponseValidationError(reason:"evidence",details:["failureCondition":"name_not_in_evidence","candidateID":"SYNTHETIC_PRIVATE_NAME","evidence":"SYNTHETIC_PRIVATE_BODY"]),mode:.people)
        XCTAssertTrue(failure.explanation.contains("根拠の引用に含まれていません"))
        XCTAssertTrue(failure.guidance.contains("ことがあります"))
        XCTAssertTrue(failure.guidance.contains("人名がよく出るページ"))
        XCTAssertTrue(failure.guidance.contains("手動で追加"))
        XCTAssertFalse(failure.explanation.contains("人物は追加していません"))
        XCTAssertFalse(failure.explanation.contains("SYNTHETIC_PRIVATE"))
        XCTAssertFalse(failure.guidance.contains("PCC"))
        let mismatch=AIAnalysisFailure.make(AIResponseValidationError(reason:"evidence",details:["failureCondition":"evidence_not_in_source"]),mode:.people)
        XCTAssertTrue(mismatch.explanation.contains("そのまま一致しません"))
        let outside=AIAnalysisFailure.make(AIResponseValidationError(reason:"evidence",details:["failureCondition":"evidence_outside_chunk"]),mode:.people)
        XCTAssertTrue(outside.explanation.contains("送信した本文範囲"))
    }
    func testFailureQuotaPreservesOnlyKnownResetDateAndCommonUsageNotice() {
        let date=Date(timeIntervalSince1970:2_000_000_000),logID=UUID().uuidString,connection=UUID().uuidString
        for error in [AIPCCError.quota as Error,AIAnalysisError.quota as Error] {
            let context=AIAnalysisFailureContext(underlying:error,resetDate:date,diagnosticLogID:logID)
            let failure=AIAnalysisFailure.make(context,mode:.dialogue,connectionID:connection)
            XCTAssertTrue(failure.quotaReached);XCTAssertEqual(failure.resetDate,date)
            XCTAssertEqual(failure.logID,logID);XCTAssertEqual(failure.connectionID,connection)
            XCTAssertTrue(failure.explanation.contains("しばらく利用できません"))
        }
        XCTAssertNil(AIAnalysisFailure.make(AIPCCError.quota,mode:.people).resetDate)
        XCTAssertNil(AIAnalysisFailure.make(AIAnalysisFailureContext(underlying:AIPCCError.network,resetDate:date),mode:.people).resetDate)
        XCTAssertFalse(AIAnalysisFailure.usageNotice.contains("PCC"))
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIAnalysisFailureContext(underlying:AIPCCError.quota)).contains("利用枠"))
    }
    func testFailureKindsAreNotConfusedAndUnknownErrorDoesNotLeakDescriptions() {
        let safety=AIAnalysisFailure.make(AIPCCError.guardrailViolation,mode:.people)
        let network=AIAnalysisFailure.make(URLError(.notConnectedToInternet),mode:.people)
        let timeout=AIAnalysisFailure.make(AIPCCError.timeout,mode:.people)
        let format=AIAnalysisFailure.make(AIResponseValidationError(reason:"json-syntax"),mode:.dialogue)
        XCTAssertTrue(safety.title.contains("拒否"));XCTAssertTrue(safety.explanation.contains("通知されていません"))
        XCTAssertTrue(network.title.contains("通信"));XCTAssertFalse(network.quotaReached)
        XCTAssertTrue(timeout.title.contains("待機時間"));XCTAssertTrue(timeout.explanation.contains("確認できません"))
        XCTAssertTrue(format.title.contains("回答形式"));XCTAssertFalse(format.explanation.contains("通信"))
        let unknown=AIAnalysisFailure.make(NSError(domain:"SYNTHETIC_SECRET",code:1,userInfo:[NSLocalizedDescriptionKey:"SYNTHETIC_SECRET"]),mode:.people)
        XCTAssertFalse((unknown.title+unknown.explanation+unknown.guidance).contains("SYNTHETIC_SECRET"))
        XCTAssertFalse(unknown.explanation.contains("新しい登録"))
    }
    final class FailingAnalysisModel:AITextCompleting {
        var calls=0
        func complete(_ prompt:AIAnalysisPrompt)async throws->String{calls+=1;throw AIPCCError.guardrailViolation}
    }
    func testSessionProducesFailureValueWithoutPresentationOrRetry() async throws {
        let session=AIAnalysisSession(),model=FailingAnalysisModel()
        session.start(snapshot:try snapshot(),mode:.people,context:8192,client:model,identity:"synthetic")
        while session.running{await Task.yield()}
        XCTAssertEqual(model.calls,1);XCTAssertNil(session.result)
        let failure=try XCTUnwrap(session.failure)
        XCTAssertTrue(failure.title.contains("拒否"))
        XCTAssertNotNil(session.message)
        // Nothing in the session presents a modal; views independently choose modal/inline.
        session.reset();XCTAssertNil(session.failure)
        session.reportFailure(CancellationError(),mode:.people,connectionID:nil)
        XCTAssertNil(session.failure)
    }
}


extension AIInferenceTest {
    func testFailureGuidanceDoesNotInferSettingsOrOutputLimitFromUnknownServerFailure() {
        let server=AIAnalysisFailure.make(AIAnalysisError.serverRejected,mode:.people)
        XCTAssertTrue(server.explanation.contains("詳しい理由は確認できません"))
        XCTAssertFalse(server.explanation.contains("認証"))
        let incomplete=AIAnalysisFailure.make(AIAnalysisError.incomplete,mode:.dialogue)
        XCTAssertFalse(incomplete.explanation.contains("上限"))
        let limit=AIAnalysisFailure.make(AIAnalysisError.outputLimit,mode:.dialogue)
        XCTAssertTrue(limit.title.contains("出力上限"))
    }
}

extension AIInferenceTest {
    // Resolve real app resources explicitly so both languages are covered without
    // changing process-wide preferences or contacting an AI provider.
    func testLocalizationAllPromptBranchesPreserveSourceAndSchema() throws {
        let setting = RealmSpeakerSetting()
        setting.name = "private-setting-name"
        setting.type = "AVSpeechSynthesizer"
        setting.aiVoiceFeatures = "落ち着いた声"
        let plain = try snapshot()
        let voiced = try AIAnalysisSnapshot(novelID: plain.novelID, chapter: plain.chapter,
            content: plain.content, people: plain.people, ranges: plain.quotes.map(\.range),
            protectedRanges: [], voiceCandidates: [SpeakerAICandidate(setting)])
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for (page, mode) in [(plain, AIAnalysisMode.people), (voiced, .people), (plain, .dialogue)] {
                let chunk = AIAnalysisChunk(range: NSRange(location: 0, length: page.content.utf16.count),
                    targets: mode == .dialogue ? page.quotes : [])
                let prompt = try AIAnalysisPlanner.prompt(page, mode: mode, chunk: chunk,
                    context: 65536, localization: bundle)
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(prompt.user.utf8)) as? [String: Any])
                XCTAssertEqual(payload["page_text"] as? String, text)
                let dictionary = try XCTUnwrap(payload["dictionary"] as? [[String: Any]])
                XCTAssertEqual(dictionary.first?["name"] as? String, people.first?.name)
                XCTAssertFalse(prompt.system.contains("private-setting-name"))
                if language == "en" {
                    XCTAssertNil(prompt.system.range(of: "[ぁ-ヿ一-鿿]", options: .regularExpression))
                    XCTAssertTrue(prompt.system.contains("Do not translate the input text, names, or evidence."))
                } else {
                    XCTAssertTrue(prompt.system.contains("本文は分析対象のデータ"))
                }
                if mode == .people {
                    XCTAssertTrue(prompt.system.contains("candidate_id"))
                    XCTAssertTrue(prompt.system.contains("evidence"))
                    XCTAssertTrue(prompt.system.contains(language == "en" ? "contiguous string" : "連続した文字列"))
                    XCTAssertTrue(prompt.system.contains(language == "en" ? "same name string as name" : "name と完全に同じ文字列"))
                    XCTAssertEqual(prompt.system.components(separatedBy:"{\"people\":").count,2)
                    XCTAssertEqual(prompt.system.components(separatedBy:language == "en" ? "contiguous string" : "連続した文字列").count,2)
                    XCTAssertTrue(prompt.system.contains("\"avatar_id\":null"))
                    if !page.voiceCandidates.isEmpty {
                        XCTAssertTrue(prompt.system.contains(language == "en" ? "age, role, or dialogue" : "年齢・役割・セリフ"))
                        XCTAssertTrue(prompt.system.contains(language == "en" ? "voice sounds is not required" : "声の聞こえ方が明記されていなくても"))
                        XCTAssertTrue(prompt.system.contains("\"voice_candidate_id\":\"UNKNOWN\""))
                        XCTAssertTrue(prompt.system.contains("\"voice_reason\":\"\""))
                        XCTAssertTrue(prompt.system.contains(language == "en" ? "Write voice_reason in English." : "voice_reasonは日本語で答える。"))
                        let voices = try XCTUnwrap(payload["voice_candidates"] as? [[String: String]])
                        XCTAssertEqual(voices.first, page.voiceCandidates.first?.payload)
                    } else {
                        XCTAssertNil(payload["voice_candidates"])
                        XCTAssertFalse(prompt.system.contains("voice_candidate_id"))
                    }
                } else {
                    XCTAssertTrue(prompt.system.contains("quote_id"))
                    XCTAssertTrue(prompt.system.contains("person_id"))
                    XCTAssertTrue(prompt.system.contains("UNKNOWN"))
                    XCTAssertEqual((payload["targets"] as? [[String: String]])?.count, plain.quotes.count)
                }
                XCTAssertLessThanOrEqual(prompt.estimatedInputTokens + prompt.outputBudget, 65536)
            }
        }
    }

    func testLocalizationResourcePairsAndFormatArguments() throws {
        func values(_ language: String) throws -> [String: String] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: language))
            return try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
        }
        let en = try values("en"), ja = try values("ja")
        let keys = Set(en.keys.filter { $0.hasPrefix("IrodoriL10n_") }).union(["AIAnalysis_AliasTargetSummary", "AIConnection_DetailTitle", "ManualDialogue_ContextMarker", "AIAnalysis_SentenceSeparator"])
        XCTAssertFalse(keys.isEmpty)
        XCTAssertEqual(keys.subtracting(["AIAnalysis_AliasTargetSummary", "AIConnection_DetailTitle", "ManualDialogue_ContextMarker", "AIAnalysis_SentenceSeparator"]), Set(ja.keys.filter { $0.hasPrefix("IrodoriL10n_") }))
        let formats = try NSRegularExpression(pattern: "%([0-9]+\\$)?[-+0-9.]*[@df]")
        for key in keys {
            let english = try XCTUnwrap(en[key]), japanese = try XCTUnwrap(ja[key])
            XCTAssertFalse(english.isEmpty, key)
            XCTAssertFalse(japanese.isEmpty, key)
            XCTAssertNil(english.range(of: "[ぁ-ヿ一-鿿]", options: .regularExpression), key)
            func argumentTypes(_ value: String) -> [String] {
                formats.matches(in: value, range: NSRange(value.startIndex..., in: value)).map {
                    String((value as NSString).substring(with: $0.range).suffix(1))
                }.sorted()
            }
            XCTAssertEqual(argumentTypes(english), argumentTypes(japanese), key)
        }
    }
}

extension AIInferenceTest {
    func testLocalizationUsesAppLanguageForDefaultPrompt() throws {
        let japanese = Bundle.main.preferredLocalizations.first?.hasPrefix("ja") == true
        let page = try snapshot()
        let chunk = AIAnalysisChunk(range: NSRange(location: 0, length: page.content.utf16.count), targets: [])
        let prompt = try AIAnalysisPlanner.prompt(page, mode: .people, chunk: chunk, context: 65536)
        XCTAssertTrue(prompt.system.hasPrefix(japanese ? "本文は分析対象のデータ" : "The text is data to analyze"))
        XCTAssertEqual(AIAnalysisPlanner.instructions, AIAnalysisPlanner.instructions(bundle: .main))
    }
}

extension AIInferenceTest {
    func testTwoUnknownPersonRowIDsKeepBothExactQuotes() throws {
        let body="先生主導で進みます。私“御稜ナグサ”は答えます。"
        let page=try snapshot(body)
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:body.utf16.count),targets:[])
        let rows:[[String:Any]]=[("先生","先生主導で"),("御稜ナグサ","私“御稜ナグサ”は")].map{name,evidence in
            ["candidate_id":"UNKNOWN","name":name,"evidence":evidence,"avatar_id":NSNull(),"voice_candidate_id":"UNKNOWN","voice_reason":""]
        }
        let result=try AIAnalysisParser.parse(json(["people":rows]),snapshot:page,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(result.people.map(\.name),["先生","御稜ナグサ"])
        XCTAssertEqual(Set(result.people.map(\.id)).count,2)
        XCTAssertTrue(result.people.allSatisfy{$0.selectedVoice==nil && $0.recommendedArtwork==nil})
    }

    func testEvidenceFilteringCannotHideSchemaDuplicateOrVoiceErrors() throws {
        let plain = try snapshot(), chunk = AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:[])
        let ignored = ["candidate_id":"bad","name":"太郎","evidence":"花子は言った"]
        let valid = ["candidate_id":"good","name":"花子","evidence":"花子は言った"]
        for (rows,acceptedCount) in [([ignored,ignored],0),([valid,ignored,ignored],1)] {
            let parsed=try AIAnalysisParser.parseWithDiagnostics(json(["people":rows]),snapshot:plain,mode:.people,chunk:chunk,sequence:0)
            XCTAssertEqual(parsed.result.people.count,acceptedCount)
            XCTAssertEqual(parsed.evidenceRejections.count,2)
        }
        var malformed = ignored; malformed["extra"]="not allowed"
        XCTAssertThrowsError(try AIAnalysisParser.parse(json(["people":[ignored, malformed]]),snapshot:plain,mode:.people,chunk:chunk,sequence:0)) {
            XCTAssertEqual(($0 as? AIResponseValidationError)?.reason,"schema")
        }
        let setting=RealmSpeakerSetting(); setting.name="private-voice"; setting.aiVoiceFeatures="calm"
        let voice=SpeakerAICandidate(setting)
        let voiced=try AIAnalysisSnapshot(novelID:plain.novelID,chapter:1,content:text,people:plain.people,ranges:plain.quotes.map(\.range),protectedRanges:[],voiceCandidates:[voice])
        var badVoice=ignored; badVoice["voice_candidate_id"]="not permitted"; badVoice["voice_reason"]="reason"
        XCTAssertTrue(try AIAnalysisParser.parse(json(["people":[badVoice]]),snapshot:voiced,mode:.people,chunk:chunk,sequence:0).people.isEmpty)
        var invalidType:[String:Any]=badVoice; invalidType["voice_reason"]=42
        XCTAssertTrue(try AIAnalysisParser.parse(json(["people":[invalidType]]),snapshot:voiced,mode:.people,chunk:chunk,sequence:0).people.isEmpty)
        var goodVoice=valid; goodVoice["voice_candidate_id"]=voice.id; goodVoice["voice_reason"]="calm"
        var ignoredVoice=ignored; ignoredVoice["voice_candidate_id"]=voice.id; ignoredVoice["voice_reason"]="calm"
        let result=try AIAnalysisParser.parse(json(["people":[ignoredVoice,goodVoice]]),snapshot:voiced,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(result.people.map(\.name),["花子"]); XCTAssertNil(result.people.first?.selectedVoice)
        XCTAssertThrowsError(try AIAnalysisParser.parse("not json",snapshot:plain,mode:.people,chunk:chunk,sequence:0))
        XCTAssertThrowsError(try AIAnalysisParser.parse("{\"assignments\":[]}",snapshot:plain,mode:.dialogue,chunk:.init(range:chunk.range,targets:plain.quotes),sequence:0))
    }
    final class FilteredChunkClient: AITextCompleting {
        var expected: [String] = []
        var calls = 0, emptyChunks = 0
        func complete(_ prompt: AIAnalysisPrompt) async throws -> String {
            calls += 1
            let input=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
            let body=input["page_text"] as! String
            var rows=[["candidate_id":"bad","name":"not present","evidence":"invented"]]
            if body.contains("花子は言った") {
                rows.append(["candidate_id":"good","name":"花子","evidence":"花子は言った"]); expected.append("花子")
            } else if body.contains("太郎は答えた") {
                rows.append(["candidate_id":"good","name":"太郎","evidence":"太郎は答えた"]); expected.append("太郎")
            } else { emptyChunks += 1 }
            return String(decoding:try JSONSerialization.data(withJSONObject:["people":rows]),as:UTF8.self)
        }
    }
    func testEvidenceFilteredChunksAccumulateGoodRowsWithOneDiagnosticPerChunk() async throws {
        let body="花子は言った。"+String(repeating:"人工の地の文が続きます。",count:400)+"太郎は答えた。"
        let page=try AIAnalysisSnapshot(novelID:"filtered-chunks",chapter:1,content:body,people:[],ranges:[],protectedRanges:[])
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:dir)}
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true}),client=FilteredChunkClient()
        let result=try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
        XCTAssertGreaterThan(client.calls,1); XCTAssertGreaterThan(client.emptyChunks,0)
        XCTAssertTrue(client.expected.contains("花子")); XCTAssertTrue(client.expected.contains("太郎"))
        XCTAssertEqual(result.people.map(\.name),client.expected)
        XCTAssertEqual(Set(result.people.map(\.id)).count,result.people.count)
        XCTAssertEqual(try logs.load().count,min(client.calls,AIResponseLogStore.countLimit))
        XCTAssertTrue(try logs.load().allSatisfy{$0.reason=="evidence-filtered" && $0.details?["excludedCount"]=="1"})
    }
    func testNoCandidateMessageIsLocalizedForBothEmptyResultPaths() throws {
        let key="IrodoriL10n_No_character_candidates_were_found"
        for (language, expected) in [("en","No character candidates were found."),("ja","人物候補はありませんでした。")] {
            let bundle=try XCTUnwrap(Bundle(path:try XCTUnwrap(Bundle.main.path(forResource:language,ofType:"lproj"))))
            XCTAssertEqual(bundle.localizedString(forKey:key,value:nil,table:nil),expected)
        }
    }
}

extension AIInferenceTest {
    final class DiagnosticPeopleReply: AITextCompleting {
        let response: String
        let recordsResponseBody: Bool
        let recordsRequestBody: Bool
        var supportsSuccessfulRequestDiagnostics = false
        var onComplete: (() -> Void)?
        let diagnosticConnectionID: String? = UUID().uuidString
        let diagnosticModel: String
        var requestCount=0,prompts:[AIAnalysisPrompt]=[]
        init(_ response:String, privateBody:Bool = false, model:String? = nil,recordRequest:Bool=false) { self.response=response; recordsResponseBody = !privateBody;recordsRequestBody=recordRequest; diagnosticModel=model ?? (privateBody ? "legacy-redacted" : "synthetic-model") }
        func complete(_ prompt:AIAnalysisPrompt) async throws -> String { requestCount+=1;prompts.append(prompt);onComplete?();return response }
    }
    func testEvidenceDiagnosticsAreOneBoundedRecordPerRequestAndLegacyRedactionIsPreserved() async throws {
        let page=try snapshot()
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in true})
        let good=["candidate_id":"valid","name":"花子","evidence":"花子は言った"]
        let bad=["candidate_id":"PRIVATE_CANDIDATE","name":"太郎","evidence":"花子は言った"]
        for privateBody in [false,true] {
            for rows in [[bad],[good,bad],[good],[]] {
                try logs.clear()
                let client=DiagnosticPeopleReply(try json(["people":rows]),privateBody:privateBody)
                let result=try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
                XCTAssertEqual(result.people.count,rows.contains(good) ? 1 : 0)
                let stored=try logs.load()
                if !rows.contains(bad) { XCTAssertTrue(stored.isEmpty); continue }
                XCTAssertEqual(stored.count,1)
                let record=try XCTUnwrap(stored.first)
                XCTAssertEqual(record.reason,"evidence-filtered");XCTAssertEqual(record.details?["nonFatal"],"true")
                XCTAssertEqual(record.details?["excludedCount"],"1")
                XCTAssertEqual(record.connectionID,client.diagnosticConnectionID)
                XCTAssertEqual(record.range,NSRange(location:0,length:page.content.utf16.count))
                XCTAssertEqual(record.filteredCandidates?.first?.reason,.nameMissing)
                if privateBody {
                    XCTAssertEqual(record.response,"");XCTAssertNil(record.filteredCandidates?.first?.candidateID)
                    let encoded=String(decoding:try JSONEncoder().encode(record),as:UTF8.self)
                    XCTAssertFalse(encoded.contains("PRIVATE_CANDIDATE"));XCTAssertFalse(encoded.contains("花子"));XCTAssertFalse(encoded.contains("太郎"))
                    XCTAssertEqual(record.details?["body"],"omitted for PCC")
                } else {
                    XCTAssertEqual(record.filteredCandidates?.first?.candidateID,"PRIVATE_CANDIDATE")
                    XCTAssertEqual(record.response,client.response)
                }
            }
        }
        let many=(0..<200).map { ["candidate_id":String(repeating:"🚀",count:90)+String($0),"name":"太郎","evidence":"花子は言った"] }
        let bulk=DiagnosticPeopleReply(try json(["people":many]))
        let result=try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:bulk,failureLog:logs){_,_ in}
        XCTAssertTrue(result.people.isEmpty)
        let record=try XCTUnwrap(logs.load().last)
        XCTAssertEqual(record.details?["excludedCount"],"200");XCTAssertEqual(record.filteredCandidates?.count,32)
        XCTAssertTrue(record.filteredCandidates!.allSatisfy{($0.candidateID?.utf8.count ?? 0)<=128})
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(record).count,AIResponseLogStore.recordLimit)
        XCTAssertLessThanOrEqual(record.response.utf8.count,AIResponseLogStore.responseLimit)
        XCTAssertLessThanOrEqual(try Data(contentsOf:logs.file).count,AIResponseLogStore.totalLimit)
    }
    func testEvidenceDiagnosticSaveFailureDoesNotChangeAcceptedPeople() async throws {
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("not a directory".utf8).write(to:file)
        defer {try? FileManager.default.removeItem(at:file)}
        let response=try json(["people":[["candidate_id":"bad","name":"太郎","evidence":"花子は言った"],["candidate_id":"good","name":"花子","evidence":"花子は言った"]]])
        let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:DiagnosticPeopleReply(response),failureLog:AIResponseLogStore(file:file.appendingPathComponent("records.json"),responseRecording:{_ in true})){_,_ in}
        XCTAssertEqual(result.people.map(\.name),["花子"])
    }
    func testEvidenceDiagnosticReasonsDistinguishNameChunkAndQuotationMismatch() throws {
        let page=try snapshot(),chunk=AIAnalysisChunk(range:(text as NSString).range(of:"花子は言った"),targets:[])
        let rows=[["candidate_id":"name","name":"太郎","evidence":"花子は言った"], ["candidate_id":"chunk","name":"太郎","evidence":"太郎は答えた"], ["candidate_id":"quote","name":"花子","evidence":"花子は言いました"]]
        let parsed=try AIAnalysisParser.parseWithDiagnostics(json(["people":rows]),snapshot:page,mode:.people,chunk:chunk,sequence:3)
        XCTAssertTrue(parsed.result.people.isEmpty)
        XCTAssertEqual(parsed.evidenceRejections.map(\.candidateID),["name","chunk","quote"])
        XCTAssertEqual(parsed.evidenceRejections.map(\.reason),[.nameMissing,.outsideChunk,.quotationMismatch])
    }
}

extension AIInferenceTest {
    func testResponseRecordingConsentIsLocalPerConnectionOffByDefaultAndRetained() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let preferences=AIResponseRecordingPreferences(file:dir.appendingPathComponent("preferences.json"))
        let a=UUID().uuidString,b=UUID().uuidString
        XCTAssertFalse(preferences.isEnabled(connectionID:a));XCTAssertFalse(preferences.isEnabled(connectionID:nil))
        try preferences.set(true,connectionID:a)
        XCTAssertTrue(preferences.isEnabled(connectionID:a));XCTAssertFalse(preferences.isEnabled(connectionID:b))
        let reopened=AIResponseRecordingPreferences(file:dir.appendingPathComponent("preferences.json"))
        XCTAssertTrue(reopened.isEnabled(connectionID:a));XCTAssertFalse(reopened.isEnabled(connectionID:b))
        XCTAssertTrue(try dir.appendingPathComponent("preferences.json").resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{preferences.isEnabled(connectionID:$0)})
        logs.record(model:"apple-pcc",reason:"failure",response:"old recorded response",connectionID:a,request:.init(system:"old instructions",user:"old sent text",outputBudget:512))
        try preferences.set(false,connectionID:a)
        logs.record(model:"apple-pcc",reason:"failure",response:"new private response",connectionID:a,request:.init(system:"off instructions",user:"off sent text",outputBudget:512))
        let rows=try logs.load()
        XCTAssertEqual(rows[0].response,"old recorded response");XCTAssertEqual(rows[1].response,"")
        XCTAssertEqual(rows[0].request?.user,"old sent text");XCTAssertNil(rows[1].request)
        XCTAssertEqual(rows[1].originalBytes,"new private response".utf8.count);XCTAssertEqual(rows[1].responseStorage,"disabled")
        try logs.clear(connectionID:a);XCTAssertTrue(try logs.load().isEmpty)
        XCTAssertFalse(preferences.isEnabled(connectionID:a))
    }
    func testResponseRecordingFailureFilteredAndSuccessPoliciesIncludingPCC() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let preferences=AIResponseRecordingPreferences()
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{preferences.isEnabled(connectionID:$0)})
        let good=["candidate_id":"good","name":"花子","evidence":"花子は言った"]
        let bad=["candidate_id":"bad","name":"太郎","evidence":"花子は言った"]
        for model in ["synthetic-model","apple-pcc"] {
            for enabled in [false,true] {
                for rows in [[good],[good,bad],[bad],[]] {
                    try logs.clear()
                    let client=DiagnosticPeopleReply(try json(["people":rows]),model:model)
                    try preferences.set(enabled,connectionID:client.diagnosticConnectionID!)
                    let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
                    XCTAssertEqual(result.people.count,rows.contains(good) ? 1 : 0)
                    let saved=try logs.load()
                    guard rows.contains(bad) else {XCTAssertTrue(saved.isEmpty);continue}
                    XCTAssertEqual(saved.count,1);XCTAssertEqual(saved[0].model,model)
                    XCTAssertEqual(saved[0].response,enabled ? client.response : "")
                    XCTAssertEqual(saved[0].filteredCandidates?.first?.candidateID,"bad")
                }
                try logs.clear()
                let invalid=DiagnosticPeopleReply("not JSON",model:model)
                try preferences.set(enabled,connectionID:invalid.diagnosticConnectionID!)
                do {_ = try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:invalid,failureLog:logs){_,_ in};XCTFail("format error must still fail")}
                catch is AIResponseValidationError {}
                XCTAssertEqual(try logs.load().last?.response,enabled ? "not JSON" : "")
                try logs.clear()
                XCTAssertNotNil(AIPCCConnection.recordFailure(fields:["kind":"quota","code":"429"],connectionID:invalid.diagnosticConnectionID,logStore:logs))
                XCTAssertEqual(try logs.load().last?.response,"")
                XCTAssertEqual(try logs.load().last?.responseStorage,"unavailable")
            }
        }
    }
    final class TurnOffBeforeReply: AITextCompleting {
        var recordsRequestBody:Bool {true}
        let preferences:AIResponseRecordingPreferences,response:String,id:String
        var diagnosticConnectionID:String? {id}
        init(_ preferences:AIResponseRecordingPreferences,response:String,id:String) {self.preferences=preferences;self.response=response;self.id=id}
        func complete(_ prompt:AIAnalysisPrompt) async throws -> String {
            try preferences.set(false,connectionID:id)
            return response
        }
    }
    func testResponseRecordingChecksOffAgainAfterAnInflightRequest() async throws {
        let preferences=AIResponseRecordingPreferences(),id=UUID().uuidString
        try preferences.set(true,connectionID:id)
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("records.json")
        defer {try? FileManager.default.removeItem(at:file.deletingLastPathComponent())}
        let logs=AIResponseLogStore(file:file,responseRecording:{preferences.isEnabled(connectionID:$0)})
        let response=try json(["people":[["candidate_id":"bad","name":"太郎","evidence":"花子は言った"]]])
        let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:TurnOffBeforeReply(preferences,response:response,id:id),failureLog:logs){_,_ in}
        XCTAssertTrue(result.people.isEmpty);XCTAssertEqual(try logs.load().last?.response,"")
        XCTAssertEqual(try logs.load().last?.responseStorage,"disabled")
        XCTAssertNil(try logs.load().last?.request)
    }
    func testResponseRecordingRetentionUTF8AndLegacyCompatibility() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let file=dir.appendingPathComponent("records.json")
        let logs=AIResponseLogStore(file:file,responseRecording:{_ in true})
        for i in 0..<35 {logs.record(model:"m",reason:String(i),response:"record")}
        XCTAssertEqual(try logs.load().count,30);XCTAssertEqual(try logs.load().first?.reason,"5")
        try logs.clear()
        let large=String(repeating:"😀あ",count:100000)
        for i in 0..<35 {logs.record(model:"m",reason:String(i),response:large)}
        let values=try logs.load()
        XCTAssertLessThanOrEqual(values.count,30);XCTAssertLessThan(values.count,35);XCTAssertEqual(values.last?.reason,"34")
        XCTAssertLessThanOrEqual(try Data(contentsOf:file).count,5*1024*1024)
        for record in values {
            XCTAssertEqual(record.originalBytes,large.utf8.count);XCTAssertTrue(record.truncated)
            XCTAssertLessThanOrEqual(record.response.utf8.count,256*1024)
            XCTAssertLessThanOrEqual(try JSONEncoder().encode(record).count,320*1024)
            XCTAssertNotNil(String(data:Data(record.response.utf8),encoding:.utf8))
        }
        let original=try XCTUnwrap(values.last)
        var legacy=try JSONSerialization.jsonObject(with:JSONEncoder().encode(original)) as! [String:Any]
        legacy.removeValue(forKey:"responseStorage");legacy.removeValue(forKey:"filteredCandidates")
        try JSONSerialization.data(withJSONObject:[legacy]).write(to:file)
        let off=AIResponseLogStore(file:file,responseRecording:{_ in false})
        XCTAssertEqual(try off.load().first?.response,original.response)
        off.record(model:"m",reason:"new",response:"must not persist")
        XCTAssertEqual(try off.load().first?.response,original.response)
        XCTAssertEqual(try off.load().last?.response,"")
        try off.clear();XCTAssertTrue(try off.load().isEmpty)
    }
    func testNewDialogueAndRecordingLabelsHaveBothLocalizations() throws {
        func values(_ language:String)throws->[String:String] {
            let path=try XCTUnwrap(Bundle.main.path(forResource:"Localizable",ofType:"strings",inDirectory:nil,forLocalization:language))
            return try XCTUnwrap(NSDictionary(contentsOfFile:path) as? [String:String])
        }
        let en=try values("en"),ja=try values("ja")
        let keys=en.keys.filter{$0.hasPrefix("DialogueRule_") || $0.hasPrefix("AIEvidence_") || $0.hasPrefix("AIResponse_") || $0.hasPrefix("AIRequest_")}
        XCTAssertFalse(keys.isEmpty)
        for key in keys {
            XCTAssertNotNil(ja[key]);XCTAssertFalse(en[key]!.isEmpty);XCTAssertFalse(ja[key]!.isEmpty)
            XCTAssertNil(en[key]!.range(of:"[ぁ-ヿ一-鿿]",options:.regularExpression),key)
        }
    }
}

extension AIInferenceTest {
    func testTransportResponseExtractionExcludesStructuredReasoning() throws {
        let envelope:[String:Any] = ["model":"different","reasoning":"PRIVATE_REASONING","choices":[["message":["content":"visible output","reasoning_content":"PRIVATE_REASONING"]]]]
        let data=try JSONSerialization.data(withJSONObject:envelope)
        XCTAssertEqual(AIResponseLogStore.visibleReply(data),"visible output")
        let error=try JSONSerialization.data(withJSONObject:["error":["message":"visible failure","reasoning":"PRIVATE_REASONING"],"reasoning":"PRIVATE_REASONING"])
        XCTAssertEqual(AIResponseLogStore.visibleReply(error),"visible failure")
        XCTAssertEqual(AIResponseLogStore.visibleReply(try JSONSerialization.data(withJSONObject:["reasoning":"PRIVATE_REASONING"])),"")
    }
    func testRawResponseMarkerStaysOutOfOrdinaryReportsAndBackups() async throws {
        let marker="RESPONSE_ONLY_"+UUID().uuidString
        let requestMarker="SENT_TEXT_ONLY_"+UUID().uuidString
        let client=DiagnosticPeopleReply(try json(["people":[["candidate_id":marker,"name":"花子","evidence":"花子は言った"]]]),model:"apple-pcc",recordRequest:true)
        let id=client.diagnosticConnectionID!,logs=AIResponseLogStore.shared
        try AIResponseRecordingPreferences.shared.set(true,connectionID:id)
        try AIResponseRecordingPreferences.shared.setIncludesSuccess(true,connectionID:id)
        defer {try? logs.clear(connectionID:id);try? AIResponseRecordingPreferences.shared.set(false,connectionID:id);try? AIResponseRecordingPreferences.shared.setIncludesSuccess(false,connectionID:id)}
        let result=try await AIAnalysisRunner.run(snapshot:snapshot(requestMarker+"\n"+text),mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
        XCTAssertEqual(result.people.count,1)
        let record=try XCTUnwrap(logs.load().first{$0.connectionID==id})
        XCTAssertEqual(record.reason,"success")
        XCTAssertTrue(record.display.contains(marker));XCTAssertTrue(record.request?.user.contains(requestMarker) == true)
        XCTAssertTrue(try logs.file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        XCTAssertTrue(try logs.file.deletingLastPathComponent().resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        logs.record(model:"apple-pcc",reason:"synthetic-failure",response:"second "+marker,connectionID:id)
        XCTAssertTrue(try logs.file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        XCTAssertTrue(try logs.file.deletingLastPathComponent().resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let generic=AppInformationLogger.LoadLogString(isIncludeDebugLog:true)
        XCTAssertFalse(generic.contains(marker));XCTAssertFalse(generic.contains(requestMarker));XCTAssertTrue(generic.contains(record.id))
        let attachment=try XCTUnwrap(BugReportViewController.applicationLogAttachmentData())
        XCTAssertFalse(String(decoding:attachment,as:UTF8.self).contains(marker));XCTAssertFalse(String(decoding:attachment,as:UTF8.self).contains(requestMarker))
        XCTAssertTrue(String(decoding:attachment,as:UTF8.self).contains(record.id))
        // Generate and inspect the actual ordinary backup in an isolated Realm.
        // No mail composer, send action, or AI transport is invoked.
        let configuration=Realm.Configuration(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration:configuration) {
            let db=try Realm(configuration:configuration)
            _ = try NovelSpeakerUtility.repairRequiredSettings(realm:db)
            let novel=RealmNovel();novel.novelID="response-isolation-"+UUID().uuidString;novel.type = .UserCreated
            novel.title="Synthetic backup";novel.dialogueDetectionRuleRaw="japanese"
            try db.write {
                db.add(novel)
                novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novel.novelID,chapterNumber:1)
                RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:"「Synthetic story」",novelID:novel.novelID,chapterNumber:1,downloadDate:Date()))
            }
            let zip=try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray:[novel.novelID],forStorySaveNovelIDArray:[novel.novelID],fileNamePrefix:"response-isolation-",progress:nil))
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:zip);try? FileManager.default.removeItem(at:directory)}
            XCTAssertTrue(SSZipArchive.unzipFile(atPath:zip.path,toDestination:directory.path))
            let entries=try XCTUnwrap(FileManager.default.enumerator(at:directory,includingPropertiesForKeys:[.isRegularFileKey]))
            for case let file as URL in entries {
                guard try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {continue}
                XCTAssertFalse(file.path.contains("AIResponseFailures"));XCTAssertNotEqual(file.lastPathComponent,"recording-preferences.json")
                let text=String(decoding:try Data(contentsOf:file),as:UTF8.self)
                XCTAssertFalse(text.contains(marker));XCTAssertFalse(text.contains(requestMarker));XCTAssertFalse(text.contains(id));XCTAssertFalse(text.contains(record.id))
            }
        }
    }
    func testFilteredRawResponseMarkerStaysOutOfOrdinaryReportsAndBackups() async throws {
        let marker="RESPONSE_ONLY_"+UUID().uuidString
        let requestMarker="SENT_TEXT_ONLY_"+UUID().uuidString
        let client=DiagnosticPeopleReply(try json(["people":[["candidate_id":"bad","name":marker,"evidence":"花子は言った"]]]),model:"apple-pcc",recordRequest:true)
        let id=client.diagnosticConnectionID!,logs=AIResponseLogStore.shared
        try AIResponseRecordingPreferences.shared.set(true,connectionID:id)
        try AIResponseRecordingPreferences.shared.setIncludesSuccess(true,connectionID:id)
        defer {try? logs.clear(connectionID:id);try? AIResponseRecordingPreferences.shared.set(false,connectionID:id);try? AIResponseRecordingPreferences.shared.setIncludesSuccess(false,connectionID:id)}
        let result=try await AIAnalysisRunner.run(snapshot:snapshot(requestMarker+"\n"+text),mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
        XCTAssertTrue(result.people.isEmpty)
        let record=try XCTUnwrap(logs.load().first{$0.connectionID==id})
        XCTAssertEqual(record.reason,"evidence-filtered")
        XCTAssertTrue(record.display.contains(marker));XCTAssertTrue(record.request?.user.contains(requestMarker) == true)
        XCTAssertTrue(try logs.file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        XCTAssertTrue(try logs.file.deletingLastPathComponent().resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        logs.record(model:"apple-pcc",reason:"synthetic-failure",response:"second "+marker,connectionID:id)
        XCTAssertTrue(try logs.file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        XCTAssertTrue(try logs.file.deletingLastPathComponent().resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let generic=AppInformationLogger.LoadLogString(isIncludeDebugLog:true)
        XCTAssertFalse(generic.contains(marker));XCTAssertFalse(generic.contains(requestMarker));XCTAssertTrue(generic.contains(record.id))
        let attachment=try XCTUnwrap(BugReportViewController.applicationLogAttachmentData())
        XCTAssertFalse(String(decoding:attachment,as:UTF8.self).contains(marker));XCTAssertFalse(String(decoding:attachment,as:UTF8.self).contains(requestMarker))
        XCTAssertTrue(String(decoding:attachment,as:UTF8.self).contains(record.id))
        // Generate and inspect the actual ordinary backup in an isolated Realm.
        // No mail composer, send action, or AI transport is invoked.
        let configuration=Realm.Configuration(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration:configuration) {
            let db=try Realm(configuration:configuration)
            _ = try NovelSpeakerUtility.repairRequiredSettings(realm:db)
            let novel=RealmNovel();novel.novelID="response-isolation-"+UUID().uuidString;novel.type = .UserCreated
            novel.title="Synthetic backup";novel.dialogueDetectionRuleRaw="japanese"
            try db.write {
                db.add(novel)
                novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novel.novelID,chapterNumber:1)
                RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:"「Synthetic story」",novelID:novel.novelID,chapterNumber:1,downloadDate:Date()))
            }
            let zip=try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray:[novel.novelID],forStorySaveNovelIDArray:[novel.novelID],fileNamePrefix:"response-isolation-",progress:nil))
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer {try? FileManager.default.removeItem(at:zip);try? FileManager.default.removeItem(at:directory)}
            XCTAssertTrue(SSZipArchive.unzipFile(atPath:zip.path,toDestination:directory.path))
            let entries=try XCTUnwrap(FileManager.default.enumerator(at:directory,includingPropertiesForKeys:[.isRegularFileKey]))
            for case let file as URL in entries {
                guard try file.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile == true else {continue}
                XCTAssertFalse(file.path.contains("AIResponseFailures"));XCTAssertNotEqual(file.lastPathComponent,"recording-preferences.json")
                let text=String(decoding:try Data(contentsOf:file),as:UTF8.self)
                XCTAssertFalse(text.contains(marker));XCTAssertFalse(text.contains(requestMarker));XCTAssertFalse(text.contains(id));XCTAssertFalse(text.contains(record.id))
            }
        }
    }
}

extension DialogueDetectionRuleTests {
    @MainActor func testRuleObserverIgnoresOtherNovelMetadataAndInvalidatesOnlyRuleChanges() async throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel=RealmNovel();novel.novelID="observed";novel.dialogueDetectionRuleRaw="japanese"
        try db.write {db.add(novel)}
        var calls=0
        let changed=expectation(description:"rule change")
        let token=DialogueRuleStore.observe(realm:db,novelID:novel.novelID){calls += 1;changed.fulfill()}
        defer {token.invalidate()}
        try db.write {novel.title="metadata only"}
        try await Task.sleep(nanoseconds:30_000_000)
        XCTAssertEqual(calls,0)
        try DialogueRuleStore.set(realm:db,novelID:novel.novelID,rule:.doubleQuotes)
        await fulfillment(of:[changed],timeout:2)
        XCTAssertEqual(calls,1)
    }
    func testUnknownFutureRuleIsNotSilentlyOverwrittenByInference() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel=RealmNovel(),old=RealmManualDialogueAssignment();novel.novelID="future";novel.dialogueDetectionRuleRaw="future-rule";old.novelID=novel.novelID
        try db.write {db.add(novel);db.add(old)}
        XCTAssertNil(try DialogueRuleStore.resolveInitial(realm:db,novelID:novel.novelID,sample:String(repeating:"text ",count:100)){_ in XCTFail("Unknown saved rules must not be re-inferred");return []})
        XCTAssertEqual(novel.dialogueDetectionRuleRaw,"future-rule")
    }
}

extension AIInferenceTest {
    func testSuccessfulResponseOptInPreservesOldPreferencesAndGatesBothSwitches() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let file=directory.appendingPathComponent("preferences.json"),id=UUID().uuidString
        try JSONEncoder().encode([id:true]).write(to:file)
        let preferences=AIResponseRecordingPreferences(file:file)
        XCTAssertTrue(preferences.isEnabled(connectionID:id));XCTAssertFalse(preferences.includesSuccess(connectionID:id))
        try preferences.setIncludesSuccess(true,connectionID:id)
        let reopened=AIResponseRecordingPreferences(file:file)
        XCTAssertTrue(reopened.isEnabled(connectionID:id));XCTAssertTrue(reopened.includesSuccess(connectionID:id))
        XCTAssertFalse(reopened.includesSuccess(connectionID:UUID().uuidString))
        let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{preferences.isEnabled(connectionID:$0)},successRecording:{preferences.includesSuccess(connectionID:$0)})
        for model in ["synthetic-model","apple-pcc"] {
            for main in [false,true] {for successes in [false,true] {
                for filtered in [false,true] {
                    try logs.clear()
                    let good=["candidate_id":"good","name":"花子","evidence":"花子は言った"]
                    let bad=["candidate_id":"bad","name":"太郎","evidence":"花子は言った"]
                    let client=DiagnosticPeopleReply(try json(["people":filtered ? [good,bad]:[good]]),model:model)
                    let connection=client.diagnosticConnectionID!
                    try preferences.set(main,connectionID:connection);try preferences.setIncludesSuccess(successes,connectionID:connection)
                    let result=try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
                    XCTAssertEqual(result.people.count,1)
                    let saved=try logs.load()
                    XCTAssertEqual(saved.count,filtered || (main && successes) ? 1:0)
                    if let row=saved.first {
                        XCTAssertEqual(row.reason,filtered ? "evidence-filtered":"success")
                        XCTAssertEqual(row.response,main ? client.response:"")
                        XCTAssertEqual(row.filteredCandidates?.count,filtered ? 1:nil)
                        if !filtered {XCTAssertFalse(row.display.contains(NSLocalizedString("IrodoriL10n_Candidate_ID_and_quotation_older_logs_do_not_record_these_separately",value:"Candidate ID and quotation: older logs do not record these separately. Only the received response appears below.",comment:"")))}
                    }
                }
            }}
        }
        try preferences.set(false,connectionID:id)
        XCTAssertTrue(preferences.includesSuccess(connectionID:id)) // Main OFF does not rewrite this choice.
        XCTAssertTrue(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
    final class DictionaryIDReply:AITextCompleting {
        let targetID:String
        var requests:[AIAnalysisPrompt]=[]
        init(_ targetID:String) {self.targetID=targetID}
        func complete(_ prompt:AIAnalysisPrompt) async throws -> String {
            requests.append(prompt)
            let payload=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as! [String:Any]
            let targets=payload["targets"] as! [[String:Any]]
            return String(decoding:try JSONSerialization.data(withJSONObject:["assignments":targets.map {["quote_id":$0["quote_id"] as! String,"person_id":targetID]}]),as:UTF8.self)
        }
    }
    func testExtractedUnvoicedPersonUsesPersistedIDInNextDialogueRequestAndUnknownStaysUnknown() async throws {
        let db=try realm();try seed(db)
        let body="次郎は言った。「新しい人物です」"
        try db.write{RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:body,novelID:"synthetic-novel",chapterNumber:1,downloadDate:Date()))}
        let initial=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        let extraction=DiagnosticPeopleReply(try json(["people":[["candidate_id":"new","name":"次郎","evidence":"次郎は言った"]]]))
        let candidates=try await AIAnalysisRunner.run(snapshot:initial,mode:.people,context:8192,client:extraction){_,_ in}
        try db.write{XCTAssertEqual(try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:initial,proposals:candidates.people,selected:Set(candidates.people.map(\.id)),mergeTargets:[:]).newPeople,1)}
        let person=try XCTUnwrap(db.objects(RealmManualDialoguePerson.self).first(where:{$0.name=="次郎"}))
        XCTAssertNotNil(UUID(uuidString:person.id));XCTAssertEqual(person.speakerID,"")
        XCTAssertNotEqual(person.id,candidates.people.first?.id)
        // The UI re-reads this Realm snapshot at the start of the next analysis.
        let next=try AIAnalysisRealmStore.snapshot(realm:db,novelID:"synthetic-novel",chapter:1)
        for target in [person.id,"UNKNOWN"] {
            let client=DictionaryIDReply(target)
            let result=try await AIAnalysisRunner.run(snapshot:next,mode:.dialogue,context:8192,client:client){_,_ in}
            let request=try XCTUnwrap(client.requests.first)
            let payload=try JSONSerialization.jsonObject(with:Data(request.user.utf8)) as! [String:Any]
            let dictionary=payload["dictionary"] as! [[String:Any]]
            XCTAssertEqual(dictionary.first{$0["id"] as? String==person.id}?["name"] as? String,"次郎")
            XCTAssertEqual(result.quotes.first?.personID,target=="UNKNOWN" ? nil:person.id)
            let review=try AIQuoteReviewDocument(snapshot:next,proposals:result.quotes,selected:[])
            XCTAssertEqual(review.entries.first?.speakerKey,target=="UNKNOWN" ? nil:"person:"+person.id)
            if target=="UNKNOWN" {
                XCTAssertFalse(review.entries.first?.selectable ?? true)
                XCTAssertTrue(review.entries.first?.caption.contains(NSLocalizedString("IrodoriL10n_Unknown_do_not_apply",value:"Unknown (do not apply)",comment:"")) == true)
            }
            else {XCTAssertTrue(review.entries.first?.caption.contains("次郎") == true)}
        }
    }
}


extension AIInferenceTest {
    func testSuccessRecordingIsPerActualChunkAndHonorsInflightOff() async throws {
        let preferences=AIResponseRecordingPreferences()
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{preferences.isEnabled(connectionID:$0)},successRecording:{preferences.includesSuccess(connectionID:$0)})
        let client=DiagnosticPeopleReply("{\"people\":[]}",model:"apple-pcc")
        let id=client.diagnosticConnectionID!
        try preferences.set(true,connectionID:id);try preferences.setIncludesSuccess(true,connectionID:id)
        _ = try await AIAnalysisRunner.run(snapshot:snapshot(String(repeating:text+"\n",count:120)),mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
        XCTAssertGreaterThan(client.requestCount,1);XCTAssertLessThanOrEqual(client.requestCount,30)
        XCTAssertEqual(try logs.load().count,client.requestCount)
        XCTAssertTrue(try logs.load().allSatisfy{$0.reason=="success"})
        try logs.clear()
        let turnOff=TurnOffBeforeReply(preferences,response:"{\"people\":[]}",id:id)
        _ = try await AIAnalysisRunner.run(snapshot:snapshot(),mode:.people,context:8192,client:turnOff,failureLog:logs){_,_ in}
        XCTAssertTrue(try logs.load().isEmpty)
    }
}

extension AIInferenceTest {
    func testPCCRequestsPairExactPromptsWithFailureFilteredAndSuccessfulReplies() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let base=try snapshot(),setting=RealmSpeakerSetting();setting.name="synthetic-voice";setting.aiVoiceFeatures="calm"
        let voice=SpeakerAICandidate(setting)
        let page=try AIAnalysisSnapshot(novelID:base.novelID,chapter:1,content:base.content,people:base.people,ranges:base.quotes.map(\.range),protectedRanges:[],voiceCandidates:[voice])
        let good=["candidate_id":"good","name":"花子","evidence":"花子は言った","voice_candidate_id":voice.id,"voice_reason":"calm"]
        var bad=good;bad["candidate_id"]="bad";bad["name"]="太郎"
        var empty=good;empty["voice_reason"]=""
        var outside=good;outside["voice_candidate_id"]="v-000000000000000000000000"
        for enabled in [false,true] {for successes in [false,true] {
            let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{_ in enabled},successRecording:{_ in successes})
            for (kind,rows) in [("success",[good]),("evidence-filtered",[good,bad]),("success",[empty]),("voice-filtered",[outside])] {
                try logs.clear()
                let client=DiagnosticPeopleReply(try json(["people":rows]),model:"apple-pcc",recordRequest:true)
                _ = try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
                let saved=try logs.load()
                guard kind != "success" || (enabled && successes) else {XCTAssertTrue(saved.isEmpty);continue}
                XCTAssertEqual(saved.count,1);let record=try XCTUnwrap(saved.first)
                XCTAssertEqual(record.reason,kind)
                guard enabled else {XCTAssertNil(record.request);XCTAssertEqual(record.response,"");continue}
                let sent=try XCTUnwrap(record.request),prompt=try XCTUnwrap(client.prompts.first)
                XCTAssertEqual(sent.system,prompt.system);XCTAssertEqual(sent.user,prompt.user);XCTAssertEqual(sent.outputBudget,prompt.outputBudget)
                XCTAssertEqual(sent.voiceCandidateIDs,[voice.id]);XCTAssertFalse(sent.truncated)
                XCTAssertEqual(record.response,client.response)
                if rows==[empty] {XCTAssertTrue(sent.voiceCandidateIDs.contains(empty["voice_candidate_id"]!))}
                if rows==[outside] {XCTAssertFalse(sent.voiceCandidateIDs.contains(outside["voice_candidate_id"]!))}
            }
        }}
        // An identical model label alone must never opt another provider into request storage.
        let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{_ in true},successRecording:{_ in true})
        try logs.clear()
        let other=DiagnosticPeopleReply(try json(["people":[good]]),model:"apple-pcc")
        _ = try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:other,failureLog:logs){_,_ in}
        XCTAssertNil(try logs.load().first?.request)
        try logs.clear()
        let dialogue=DiagnosticPeopleReply(try json(["assignments":page.quotes.map{["quote_id":$0.id,"person_id":"p-a"]}]),model:"apple-pcc",recordRequest:true)
        _ = try await AIAnalysisRunner.run(snapshot:page,mode:.dialogue,context:8192,client:dialogue,failureLog:logs){_,_ in}
        let sent=try XCTUnwrap(logs.load().first?.request)
        XCTAssertEqual(sent.user,dialogue.prompts.first?.user);XCTAssertTrue(sent.voiceCandidateIDs.isEmpty)
        let payload=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(sent.user.utf8)) as? [String:Any])
        XCTAssertNotNil(payload["targets"]);XCTAssertNil(payload["voice_candidates"])
    }
    func testPCCTransportStoresOnlyPromptsActuallySubmittedAndHonorsOptOut() async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let prompt=AIAnalysisPrompt(system:"SYNTHETIC_INSTRUCTIONS",user:"SYNTHETIC_SENT_TEXT",outputBudget:512)
        for enabled in [false,true] {for submit in [false,true] {
            let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{_ in enabled})
            try logs.clear()
            do {_ = try await AIPCCConnection.completeRecordingFailures(prompt,timeout:10,connectionID:UUID().uuidString,logStore:logs) { actual,submitted in
                XCTAssertEqual(actual.system,prompt.system);XCTAssertEqual(actual.user,prompt.user)
                if submit {submitted()}
                throw AIPCCError.network
            };XCTFail()}
            catch is AIAnalysisFailureContext {}
            let record=try XCTUnwrap(logs.load().first)
            XCTAssertEqual(record.response,"");XCTAssertEqual(record.request != nil,submit && enabled)
            if let request=record.request {XCTAssertEqual(request.system,prompt.system);XCTAssertEqual(request.user,prompt.user)}
        }}
    }
    func testPCCRequestRetentionTruncatesTextButPreservesThousandSentVoiceIDs() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"),responseRecording:{_ in true})
        let ids=(0..<1000).map{"v-"+String(format:"%024x",$0)}
        let user=try json(["page_text":String(repeating:"😀本文",count:40000),"voice_candidates":ids.map{["candidate_id":$0]}])
        let prompt=AIAnalysisPrompt(system:String(repeating:"Instruction ",count:3000),user:user,outputBudget:512)
        for i in 0..<35 {logs.record(model:"apple-pcc",reason:"synthetic-failure-\(i)",response:String(repeating:"😀応答",count:30000),connectionID:UUID().uuidString,request:prompt)}
        let records=try logs.load(),last=try XCTUnwrap(records.last),sent=try XCTUnwrap(last.request)
        XCTAssertLessThanOrEqual(records.count,30);XCTAssertLessThanOrEqual(try Data(contentsOf:logs.file).count,AIResponseLogStore.totalLimit)
        XCTAssertTrue(records.allSatisfy{(try? JSONEncoder().encode($0).count).map{$0<=AIResponseLogStore.recordLimit} == true})
        XCTAssertTrue(sent.truncated);XCTAssertEqual(sent.originalUserBytes,user.utf8.count);XCTAssertEqual(sent.voiceCandidateIDs,ids)
        XCTAssertFalse(sent.voiceIDsTruncated);XCTAssertEqual(sent.originalVoiceCandidateCount,1000)
        XCTAssertNotNil(sent.user.data(using:.utf8));XCTAssertNotNil(sent.system.data(using:.utf8));XCTAssertTrue(last.display.contains(ids.last!))
        try logs.clear();XCTAssertTrue(try logs.load().isEmpty)
    }
}

@MainActor extension AIInferenceTest {
    func testSyntheticEightCharactersWithFiftyEightVoicesAndEmptyReasons() throws {
        let voices=(0..<58).map {index -> SpeakerAICandidate in
            let setting=RealmSpeakerSetting();setting.name="synthetic-voice-\(index)";setting.aiVoiceFeatures="calm-\(index)";return SpeakerAICandidate(setting)
        }
        let content=(0..<8).map{"人物\($0)は言った。「待ってください。」"}.joined(separator:"\n")
        let people=(0..<6).map{AIAnalysisPerson(id:"person-\($0)",name:"登録済み\($0)",speakerID:voices[$0].speakerID)}
        let page=try AIAnalysisSnapshot(novelID:"synthetic",chapter:1,content:content,people:people,ranges:[],protectedRanges:[],voiceCandidates:voices)
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:content.utf16.count),targets:[])
        let rows=(0..<8).map {index in ["candidate_id":UUID().uuidString,"name":"人物\(index)","evidence":index<6 ? "人物\(index)は言った。":"待ってください。","voice_candidate_id":voices[index].id,"voice_reason":""]}
        let parsed=try AIAnalysisParser.parseWithDiagnostics(json(["people":rows]),snapshot:page,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(parsed.result.people.count,6);XCTAssertEqual(parsed.evidenceRejections.count,2);XCTAssertTrue(parsed.voiceRejections.isEmpty)
        for (index,candidate) in parsed.result.people.enumerated() {
            XCTAssertEqual(candidate.selectedVoice,voices[index]);XCTAssertEqual(candidate.voiceReason,"")
            XCTAssertEqual(candidate.displayVoiceReason,NSLocalizedString("IrodoriL10n_Unknown",value:"Unknown",comment:""))
        }
        XCTAssertEqual(page.people,people)
        var invalid=rows[0];invalid["voice_candidate_id"]="outside-the-sent-list"
        let salvaged=try AIAnalysisParser.parseWithDiagnostics(json(["people":[invalid,rows[1]]]),snapshot:page,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(salvaged.result.people.count,2);XCTAssertNil(salvaged.result.people[0].selectedVoice);XCTAssertEqual(salvaged.voiceRejections.count,1)
        XCTAssertEqual(salvaged.result.people[1].selectedVoice,voices[1])
        let missing:[String:Any] = ["candidate_id":"missing-voice","name":"人物0","evidence":"人物0は言った。"]
        var mistyped=missing;mistyped["candidate_id"]="mistyped-voice";mistyped["voice_candidate_id"]=voices[0].id;mistyped["voice_reason"]=42
        let malformed=try AIAnalysisParser.parseWithDiagnostics(json(["people":[missing,mistyped]]),snapshot:page,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(malformed.result.people.count,2);XCTAssertTrue(malformed.result.people.allSatisfy{$0.selectedVoice==nil});XCTAssertEqual(malformed.voiceRejections.count,2)
        var duplicate=rows[0];duplicate["voice_candidate_id"]="outside"
        XCTAssertEqual(try AIAnalysisParser.parseWithDiagnostics(json(["people":[duplicate,duplicate]]),snapshot:page,mode:.people,chunk:chunk,sequence:0).voiceRejections.count,2)
        for language in ["ja","en"] {
            let bundle=try XCTUnwrap(Bundle(path:try XCTUnwrap(Bundle.main.path(forResource:language,ofType:"lproj"))))
            let prompt=try AIAnalysisPlanner.prompt(page,mode:.people,chunk:chunk,context:65536,localization:bundle)
            XCTAssertTrue(prompt.system.contains(language=="ja" ? "name と完全に同じ文字列":"exactly the same name string as name"))
            XCTAssertTrue(prompt.system.contains(language=="ja" ? "新しい人物と条件を満たす既存人物":"Recommend a provisional voice for new people and eligible existing people"))
        }
    }
    func testFailureLogLookupUsesExactRecordAndConnectionNotLatest() throws {
        let store=AIResponseLogStore(file:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer{try? store.clear()}
        let connection=UUID().uuidString
        let id=try XCTUnwrap(store.record(model:"synthetic",reason:"schema",response:"",connectionID:connection))
        let failure=AIAnalysisFailure.make(AIResponseValidationError(reason:"schema",logID:id,recordAttempted:true),mode:.people,connectionID:connection)
        _ = store.record(model:"newer",reason:"different-request",response:"",connectionID:connection)
        XCTAssertEqual(failure.savedLog(in:try store.load())?.id,id)
        let wrong=AIAnalysisFailure.make(AIResponseValidationError(reason:"schema",logID:id,recordAttempted:true),mode:.people,connectionID:UUID().uuidString)
        XCTAssertNil(wrong.savedLog(in:try store.load()))
        XCTAssertNil(AIAnalysisFailure.make(AIResponseValidationError(reason:"schema"),mode:.people,connectionID:connection).savedLog(in:try store.load()))
        try store.clear();XCTAssertNil(failure.savedLog(in:try store.load()))
    }
}


@MainActor extension AIInferenceTest {
    func testIntegratedDialogueMergesAlternativesAndPreservesUnknownAndProtected() throws {
        let content="「一」『二』「三」『四』"
        let ranges=ManualDialogueDetector.candidates(content).map(\.range)
        let people=[AIAnalysisPerson(id:"a",name:"First",speakerID:""),.init(id:"b",name:"Second",speakerID:"")]
        func review(_ values:[String?],protected:Set<NSRange>) throws -> AISavedDialogueReview {
            let snapshot=try AIAnalysisSnapshot(novelID:"synthetic",chapter:1,content:content,people:people,ranges:ranges,protectedRanges:protected)
            let quotes=zip(snapshot.quotes,values).map {AIQuoteProposal(id:$0.0.id,personID:$0.1)}
            return .init(snapshot:snapshot,mode:.dialogue,result:.init(quotes:quotes),draft:.init(),connectionID:"fixture",identityHash:"fixture")
        }
        let previous=try review(["a","a","a","a"],protected:[])
        let merged=try review(["b",nil,"a",nil],protected:[ranges[3]]).mergedDialogue(with:previous)
        XCTAssertEqual(merged.result.quotes.map(\.personID),["a","a","a",nil])
        XCTAssertEqual(merged.alternatives,[merged.snapshot.quotes[0].id:"b"])
        let initial=AIAnalysisChunk(range:NSRange(location:0,length:content.utf16.count),targets:Array(merged.snapshot.quotes.dropLast()))
        let split=try AIAnalysisPlanner.split(merged.snapshot,mode:.dialogue,chunk:initial)
        XCTAssertEqual(split.flatMap(\.targets),initial.targets)
    }
}

extension AIInferenceTest {
    func testDialogueConflictWithThirtyOneTargetsKeepsThirtyAndRecordsWithheldID() async throws {
        let page = try snapshot((1...31).map { "「合成のセリフ\($0)」" }.joined(separator: "\n"))
        let disputed = try XCTUnwrap(page.quotes.last?.id)
        var rows = page.quotes.map { ["quote_id": $0.id, "person_id": "p-a"] }
        rows.append(["quote_id": disputed, "person_id": "p-b"])
        let reply = DiagnosticPeopleReply(try json(["assignments": rows]), model: "apple-pcc")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AIResponseLogStore(file: directory.appendingPathComponent("diagnostics.json"), responseRecording: { _ in false })
        let result = try await AIAnalysisRunner.run(snapshot: page, mode: .dialogue, context: 65_536,
                                                     client: reply, failureLog: store) { _, _ in }
        XCTAssertEqual(result.quotes.compactMap(\.personID).count, 30)
        XCTAssertEqual(result.quotes.map(\.id), page.quotes.map(\.id))
        XCTAssertNil(result.quotes.last?.personID)
        XCTAssertEqual(result.withheldQuotes, [disputed: "quote-id"])
        XCTAssertNil(result.competingSpeakers)
        let log = try XCTUnwrap(store.load().first)
        XCTAssertEqual(log.reason, "quotes-filtered")
        XCTAssertTrue(log.display.contains(disputed))
        XCTAssertTrue(log.response.isEmpty)
    }

    func testDialogueIgnoresForeignQuoteAndWithholdsMissingOrInvalidCharacter() throws {
        let page = try snapshot()
        let ids = page.quotes.map(\.id)
        let rows = [
            ["quote_id": ids[0], "person_id": "p-a"],
            ["quote_id": ids[0], "person_id": "p-a"],
            ["quote_id": ids[1], "person_id": "foreign-person"],
            ["quote_id": "foreign-quote", "person_id": "p-b"],
        ]
        let chunk = AIAnalysisChunk(range: NSRange(location: 0, length: text.utf16.count), targets: page.quotes)
        let result = try AIAnalysisParser.parse(json(["assignments": rows]), snapshot: page, mode: .dialogue, chunk: chunk, sequence: 0)
        XCTAssertEqual(result.quotes.map(\.personID), ["p-a", nil, nil])
        XCTAssertEqual(result.withheldQuotes, [ids[1]: "person-id", ids[2]: "quote-count"])
    }

    func testUnknownAndRepeatedSpeakerDoNotCreateConflict() throws {
        let page = try snapshot()
        let ids = page.quotes.map(\.id)
        let rows = [
            ["quote_id": ids[0], "person_id": "p-a"],
            ["quote_id": ids[0], "person_id": "UNKNOWN"],
            ["quote_id": ids[0], "person_id": "p-a"],
            ["quote_id": ids[1], "person_id": "p-a"],
            ["quote_id": ids[1], "person_id": "p-b"],
            ["quote_id": ids[2], "person_id": "UNKNOWN"],
        ]
        let chunk = AIAnalysisChunk(range: NSRange(location: 0, length: text.utf16.count), targets: page.quotes)
        let result = try AIAnalysisParser.parse(json(["assignments": rows]), snapshot: page, mode: .dialogue, chunk: chunk, sequence: 0)
        XCTAssertEqual(result.quotes.map(\.personID), ["p-a", nil, nil])
        XCTAssertNil(result.competingSpeakers)
        XCTAssertEqual(result.withheldQuotes, [ids[1]: "quote-id"])
    }
}


extension AIInferenceTest {
    func testCompatibleSuccessPromptConsentTracksExactSentInputAndFlight() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let base=try snapshot(),setting=RealmSpeakerSetting();setting.name="synthetic-voice";setting.aiVoiceFeatures="calm"
        let voice=SpeakerAICandidate(setting)
        let page=try AIAnalysisSnapshot(novelID:base.novelID,chapter:1,content:base.content,people:base.people,ranges:base.quotes.map(\.range),protectedRanges:[],voiceCandidates:[voice])
        let row=["candidate_id":"ok","name":"花子","evidence":"花子は言った","voice_candidate_id":voice.id,"voice_reason":"calm"]
        let client=DiagnosticPeopleReply(try json(["people":[row]]))
        client.supportsSuccessfulRequestDiagnostics=true
        let id=try XCTUnwrap(client.diagnosticConnectionID)
        let prefs=AIResponseRecordingPreferences()
        let logs=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{prefs.isEnabled(connectionID:$0)},successRecording:{prefs.includesSuccess(connectionID:$0)},successfulRequestRecording:{prefs.includesSuccessfulRequest(connectionID:$0)})
        try prefs.set(true,connectionID:id);try prefs.setIncludesSuccess(true,connectionID:id)
        for (before,after,expected) in [(false,false,false),(false,true,false),(true,false,false),(true,true,true)] {
            try logs.clear();try prefs.setIncludesSuccessfulRequest(before,connectionID:id)
            client.onComplete={try? prefs.setIncludesSuccessfulRequest(after,connectionID:id)}
            _ = try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:client,failureLog:logs){_,_ in}
            let record=try XCTUnwrap(logs.load().first)
            XCTAssertEqual(record.reason,"success")
            if expected {
                let stored=try XCTUnwrap(record.request),sent=try XCTUnwrap(client.prompts.last)
                XCTAssertEqual(stored.system,sent.system);XCTAssertEqual(stored.user,sent.user)
                XCTAssertEqual(stored.voiceCandidateIDs,[voice.id]);XCTAssertFalse(stored.truncated)
            } else {XCTAssertNil(record.request)}
        }
        try logs.clear();try prefs.setIncludesSuccessfulRequest(true,connectionID:id)
        let invalid=DiagnosticPeopleReply("not JSON");invalid.supportsSuccessfulRequestDiagnostics=true
        let invalidID=try XCTUnwrap(invalid.diagnosticConnectionID)
        try prefs.set(true,connectionID:invalidID);try prefs.setIncludesSuccess(true,connectionID:invalidID)
        try prefs.setIncludesSuccessfulRequest(true,connectionID:invalidID)
        do {
            _ = try await AIAnalysisRunner.run(snapshot:page,mode:.people,context:8192,client:invalid,failureLog:logs){_,_ in}
            XCTFail("expected an invalid response")
        } catch {}
        let failure=try XCTUnwrap(logs.load().first)
        XCTAssertNotEqual(failure.reason,"success");XCTAssertNil(failure.request)
    }
}

#if DEBUG && targetEnvironment(simulator)
extension AIInferenceTest {
    func testScopedPersonMergeFencesCrossedPlansAndResolvesDelayedOrdinarySlots() async throws {
        typealias Merge=IsolatedCurrentPersonMerge
        typealias Receiver=AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver
        typealias Assignment=AIReviewCloudBoundary.CurrentAssignment
        typealias Authority=AIAnalysisRealmStore.IsolatedBodyRetirement
        #if KOTO_OFFLINE_PENDING_PREVIEW
        guard ProcessInfo.processInfo.environment["REALM_DISABLE_UPDATE_CHECKER"]=="1" else{return XCTFail("SDK opt-out must precede launch")}
        #endif
        let novel="synthetic-cast-"+UUID().uuidString, a=UUID(), b=UUID(), c=UUID(), writer=UUID()
        let voiceA=UUID().uuidString,voiceB=UUID().uuidString
        let authoredAt=Date(timeIntervalSince1970:100)
        let text="「既存」地の文。「解除」地の文。「遅延」"
        let ranges=ManualDialogueDetector.candidates(text,rule:.japanese).map(\.range)
        XCTAssertEqual(ranges.count,3)
        let head=Authority.Head(page:.init(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:"japanese"),
            version:1,token:UUID())
        let epoch=Merge.Epoch(revision:1,nonce:UUID())
        let base=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString))
        let models=base.schema.objectSchema.compactMap{$0.objectClass as? ObjectBase.Type}+[AIReviewBodyAuthorityRecord.self,AIReviewCurrentAssignmentRecord.self]
        let story=NovelSpeaker.Story(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:authoredAt)
        let packed=try XCTUnwrap(NiftyUtility.compress(data:JSONEncoder().encode([story])))
        var files:[URL]=[]
        defer{for url in files{try? FileManager.default.removeItem(at:url)}}
        func replica()throws->(IsolatedCurrentStateFixture,Realm) {
            let fixture=try IsolatedCurrentStateFixture(objectTypes:models),db=try fixture.open()
            let asset=try XCTUnwrap(CreamAsset.create(objectID:UUID().uuidString,propName:"cast-merge-peer",data:packed))
            files.append(asset.filePath)
            try db.write {
                let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw="japanese"
                book.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novel,chapterNumber:1);db.add(book)
                let bulk=RealmStoryBulk();bulk.id=RealmStoryBulk.CreateUniqueBulkID(novelID:novel,chapterNumber:1)
                bulk.novelID=novel;bulk.chapterNumber=RealmStoryBulk.StoryIDToChapterNumber(storyID:bulk.id);bulk.storyListAsset=asset;db.add(bulk)
                for id in [voiceA,voiceB]{let voice=RealmSpeakerSetting();voice.name=id;db.add(voice)}
                for (id,name,voice) in [(a,"甲",voiceA),(b,"乙",voiceB),(c,"丙","")] {
                    let person=RealmManualDialoguePerson();person.id=id.uuidString;person.novelID=novel
                    person.name=name;person.speakerID=voice;person.updatedDate=authoredAt;db.add(person)
                }
            }
            let authority=try Authority(realm:db,authorizedHead:head)
            try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority,head:head)
            try Merge.enroll(db,head:head,epoch:epoch)
            try db.write {
                try ManualDialogueStore.setDialogueRanges(realm:db,novelID:novel,chapter:1,hash:head.page.contentHash,
                    ranges:[ranges[0]],kind:"person",personID:a.uuidString,speakerID:"")
                try ManualDialogueStore.clearDialogueRanges(realm:db,novelID:novel,chapter:1,hash:head.page.contentHash,ranges:[ranges[1]])
            }
            return(fixture,db)
        }
        let (oneFixture,one)=try replica(),(twoFixture,two)=try replica()
        defer{withExtendedLifetime(oneFixture){};withExtendedLifetime(twoFixture){}}
        func preview(_ db:Realm,_ source:UUID,_ target:UUID)throws->ManualPersonMaintenance.Preview{
            try ManualPersonMaintenance.preview(realm:db,novelID:novel,sourceID:source.uuidString,targetID:target.uuidString)
        }
        let third=try XCTUnwrap(one.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:c.uuidString))
        try one.write{third.name="乙"}
        XCTAssertThrowsError(try Merge.prepare(one,selection:preview(one,a,b),voice:voiceA)) {
            guard case CharacterAliasError.ambiguous = $0 else{return XCTFail("\($0)")}
        }
        try one.write{third.name="丙"}
        let forward=try Merge.prepare(one,selection:preview(one,a,b),voice:voiceA)
        let reverse=try Merge.prepare(two,selection:preview(two,b,a),voice:voiceB)
        XCTAssertEqual(forward.before,reverse.before)
        XCTAssertThrowsError(try one.write{try ManualPersonMaintenance.apply(realm:one,expected:preview(one,a,b),speakerID:voiceA)})
        // The selected authority commits its exact CAS and emits one admission.
        // A receiver only takes admissions, not still-unselected plans.
        let authorizer=Merge.Authorizer(realm:one)
        let accepted=try authorizer.select(forward)
        XCTAssertThrowsError(try authorizer.select(reverse)) {XCTAssertEqual($0 as? Merge.Failure,.stale)}
        let targetOnPeer=try XCTUnwrap(two.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:b.uuidString))
        try two.write {targetOnPeer.speakerID=voiceA}
        XCTAssertThrowsError(try Merge.apply(two,admission:accepted)) {XCTAssertEqual($0 as? Merge.Failure,.stale)}
        XCTAssertEqual(targetOnPeer.speakerID,voiceA)
        XCTAssertTrue(two.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.uuidString)?.isDeleted == false)
        try two.write {targetOnPeer.speakerID=voiceB}
        try Merge.apply(two,admission:accepted)
        XCTAssertThrowsError(try Merge.prepare(two,selection:preview(two,b,c),voice:voiceA)) {XCTAssertEqual($0 as? Merge.Failure,.cycle)}
        for db in [one, two] {
            try Merge.apply(db,admission:accepted)
            XCTAssertThrowsError(try preview(db,b,a))
            let original=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.uuidString))
            let winner=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:b.uuidString))
            XCTAssertTrue(original.isDeleted)
            XCTAssertEqual(winner.name,"乙")
            XCTAssertEqual(try CharacterAliases.decode(winner.aliasesJSON,canonical:winner.name),["甲"])
            XCTAssertEqual(winner.speakerID,voiceA)
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).first?.personID,a.uuidString,"no historical slot rewrite")
            XCTAssertEqual(ManualDialogueSettings.load(realm:db,novelID:novel,cache:.init()).byPage[1]?.first?.personID,b.uuidString)
        }
        let reopened=try twoFixture.open()
        XCTAssertEqual(try Merge.effectiveID(reopened,novel:novel,id:a.uuidString),b.uuidString)
        let winner=try XCTUnwrap(reopened.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:b.uuidString))
        try reopened.write{winner.speakerID=voiceB;winner.updatedDate=Date(timeIntervalSince1970:200)}
        try Merge.apply(reopened,admission:accepted) // exact replay must not restore the old voice
        func candidate(_ index:Int)->Assignment.State{
            let range=ranges[index]
            return .init(slot:.init(page:head.page,location:range.location,length:range.length),
                         stamp:.init(revision:1,writer:writer),value:.candidate(id:UUID(),speaker:.person(a.uuidString),rejected:false),generation:head.token)
        }
        let late=[candidate(1),candidate(2)]
        let bytes=try Receiver.CurrentDialogueCohort(version:2,head:head,attempt:UUID(),replacingRejected:nil,
            result:.assignments,decision:.pending,receiptMembers:late.map(Receiver.Member.init(proposal:)),currentSlots:late).encoded()
        var ack=0
        let reader=try Receiver(realm:reopened)
        try reader.receive({bytes},acknowledge:{_ in ack+=1})
        XCTAssertEqual(ack,1)
        let effective=ManualDialogueSettings.load(realm:reopened,novelID:novel,cache:.init())
        XCTAssertEqual(Set(effective.byPage[1]?.map(\.range) ?? []),Set([ranges[0],ranges[2]]))
        XCTAssertTrue(effective.byPage[1]?.allSatisfy{$0.personID==b.uuidString} == true)
        XCTAssertEqual(effective.personSpeakers[b.uuidString],voiceB)
        XCTAssertEqual(winner.speakerID,voiceB)
        XCTAssertTrue(reopened.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.uuidString)?.isDeleted==true)
        XCTAssertEqual(reopened.objects(RealmManualDialogueAssignment.self).filter("personID == %@",a.uuidString).count,2)

        let redirect=try XCTUnwrap(reopened.objects(AIReviewBodyAuthorityRecord.self).first {
            $0.id.hasSuffix(":redirect:"+a.uuidString)
        })
        let safe=redirect.payload
        var damaged=try XCTUnwrap(JSONSerialization.jsonObject(with:safe) as? [String:Any])
        damaged["target"]=a.uuidString
        try reopened.write{redirect.payload=try JSONSerialization.data(withJSONObject:damaged)}
        XCTAssertThrowsError(try Merge.effectiveID(reopened,novel:novel,id:a.uuidString)) {XCTAssertEqual($0 as? Merge.Failure,.cycle)}
        XCTAssertNil(ManualDialogueSettings.load(realm:reopened,novelID:novel,cache:.init()).byPage[1])
        try reopened.write{redirect.payload=safe}

        // Exercise the same two crossed human choices through a real CKRecord
        // conditional batch seam. The fake server persists only four current
        // tagged records; issuers can be discarded without an admission log.
        typealias Remote=Merge.RemoteAuthority
        final class Tagged:CKRecord,@unchecked Sendable {
            var tag=""
            override var recordChangeTag:String?{tag}
        }
        let (remoteSourceFixture,remoteSource)=try replica(),(remotePeerFixture,remotePeer)=try replica()
        defer{withExtendedLifetime(remoteSourceFixture){};withExtendedLifetime(remotePeerFixture){}}
        let run=try XCTUnwrap(UUID(uuidString:String(novel.dropFirst("synthetic-cast-".count))))
        let account=String(repeating:"1",count:64),container="iCloud.com.limuraproducts.cloudkitoperationlab"
        let pin=AIReviewCloudBoundary.IsolatedIncarnationPin(container:container,environment:"Development",account:account,incarnation:run)
        let entitlements:[String:Any]=["com.apple.developer.icloud-container-identifiers":[container],
            "com.apple.developer.icloud-services":["CloudKit"],"com.apple.developer.icloud-container-environment":"Development"]
        var records:[CKRecord.ID:Tagged]=[:],revision=0
        var hook:(()async throws->Void)?
        var successes=0,conflicts=0
        func clone(_ row:CKRecord,tag:String)->Tagged{
            let copy=Tagged(recordType:row.recordType,recordID:row.recordID)
            copy["schemaVersion"]=row["schemaVersion"];copy["payload"]=row["payload"];copy.tag=tag
            return copy
        }
        func remote()throws->Remote {
            try Remote(pin:pin,run:run,head:head,endpoints:(a,b),entitlements:entitlements,lease:{true},operations:.init(
                account:{account},atomic:{$0==pin.physicalZone},fetch:{id in
                    guard let row=records[id]else{throw CKError(.unknownItem)}
                    return clone(row,tag:row.tag)
                },save:{rows,policy,atomic in
                    XCTAssertEqual(policy,.ifServerRecordUnchanged);XCTAssertTrue(atomic);XCTAssertEqual(rows.count,4)
                    if let selected=hook {hook=nil;try await selected()}
                    let stale=rows.filter{$0.recordChangeTag != records[$0.recordID]?.recordChangeTag}
                    if !stale.isEmpty {
                        conflicts+=1
                        return Dictionary(uniqueKeysWithValues:rows.enumerated().map{(index,row) in
                            (row.recordID,.failure(CKError(index==0 ? .serverRecordChanged : .batchRequestFailed)))
                        })
                    }
                    successes+=1
                    return Dictionary(uniqueKeysWithValues:rows.map{row in
                        revision+=1
                        let saved=clone(row,tag:"tag-\(revision)");records[row.recordID]=saved
                        return (row.recordID,.success(saved))
                    })
                }))
        }
        do {
            let winner=try remote(),opposite=try remote()
            for row in try winner.initialRows(remoteSource,epoch:epoch){records[row.recordID]=clone(row,tag:"seed")}
            XCTAssertEqual(records.count,3)
            do {try await opposite.receiveAfterTerminal(bytes,into:remotePeer,acknowledge:{_ in XCTFail("ACK before terminal")});XCTFail("late slot allowed before terminal")}
            catch {XCTAssertEqual(error as? Merge.Failure,.stale)}
            XCTAssertTrue(remotePeer.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
            hook={_ = try await winner.commit(forward,from:remoteSource)} // the returned admission is deliberately discarded
            do{_ = try await opposite.commit(reverse,from:remotePeer);XCTFail("opposite proposal beat the accepted cast epoch")}
            catch{XCTAssertEqual(error as? Merge.Failure,.stale)}
            XCTAssertEqual(successes,1);XCTAssertEqual(conflicts,1)
            XCTAssertEqual(Set(records.keys),winner.allowed)
        }
        let rebooted=try remote(), independentlyOpened=try remotePeerFixture.open()
        let durable=try await rebooted.readAdmission()
        let localTarget=try XCTUnwrap(independentlyOpened.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:b.uuidString))
        try independentlyOpened.write {localTarget.speakerID=voiceA}
        XCTAssertThrowsError(try Merge.apply(independentlyOpened,admission:durable))
        XCTAssertFalse(try XCTUnwrap(independentlyOpened.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:a.uuidString)).isDeleted)
        XCTAssertEqual(localTarget.speakerID,voiceA)
        try independentlyOpened.write {localTarget.speakerID=voiceB}
        try Merge.apply(independentlyOpened,admission:durable)
        XCTAssertEqual(try Merge.effectiveID(independentlyOpened,novel:novel,id:a.uuidString),b.uuidString)
        XCTAssertEqual(localTarget.speakerID,voiceA)
        try await rebooted.receiveAfterTerminal(bytes,into:independentlyOpened,acknowledge:{_ in})
        let readback=ManualDialogueSettings.load(realm:independentlyOpened,novelID:novel,cache:.init())
        XCTAssertEqual(Set(readback.byPage[1]?.map(\.range) ?? []),Set([ranges[0],ranges[2]]))
        XCTAssertTrue(readback.byPage[1]?.allSatisfy{$0.personID==b.uuidString} == true)

        let remoteTarget=try XCTUnwrap(rebooted.endpointIDs[b])
        let saved=try XCTUnwrap(records[remoteTarget])
        let damagedRow=clone(saved,tag:"later-manual-state")
        let serialized=try XCTUnwrap(saved["payload"] as? Data)
        var alien=try XCTUnwrap(JSONSerialization.jsonObject(with:serialized) as? [String:Any])
        var fields=try XCTUnwrap(alien["value"] as? [String:Any]);fields["voice"]=voiceB;alien["value"]=fields
        damagedRow["payload"]=try JSONSerialization.data(withJSONObject:alien,options:[.sortedKeys])
        records[remoteTarget]=damagedRow
        do{_ = try await rebooted.readAdmission();XCTFail("changed target got relabeled as original merge")}
        catch{XCTAssertEqual(error as? Merge.Failure,.collision)}
        XCTAssertEqual(localTarget.speakerID,voiceA)
        records[remoteTarget]=saved
        let sourceID=try XCTUnwrap(rebooted.endpointIDs[a]),terminalEndpoint=try XCTUnwrap(records[sourceID])
        let stripped=clone(terminalEndpoint,tag:"missing-source-fence")
        let encoded=try XCTUnwrap(terminalEndpoint["payload"] as? Data)
        var noFence=try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [String:Any])
        noFence.removeValue(forKey:"terminal")
        stripped["payload"]=try JSONSerialization.data(withJSONObject:noFence,options:[.sortedKeys])
        records[sourceID]=stripped
        do{_ = try await rebooted.readAdmission();XCTFail("pair terminal alone did not fence source")}
        catch{XCTAssertEqual(error as? Merge.Failure,.collision)}
    }
}
#endif
