import Foundation
import CloudKit
import IceCream
import RealmSwift
import XCTest
@testable import NovelSpeaker

final class AIReviewCloudBoundaryTests: XCTestCase {}

#if targetEnvironment(simulator)
// Match the historical table name without reintroducing it into app schemas.
@objc(RealmManualDialogueAIPhaseReceipt)
private final class LegacyPhaseReceiptFixture: Object {
    @objc dynamic var id=""
    @objc dynamic var runID=""
    @objc dynamic var novelID=""
    @objc dynamic var chapter=0
    @objc dynamic var contentHash=""
    @objc dynamic var ruleIdentity=""
    @objc dynamic var phase=""
    @objc dynamic var disposition=""
    override class func primaryKey() -> String? {"id"}
    override class func shouldIncludeInDefaultSchema() -> Bool {false}
}
extension AIReviewCloudBoundaryTests {
    @MainActor func testRetiredAdoptionMigrationKeepsOrdinaryDataAndDirectCursor() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("retired-ai-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file=dir.appendingPathComponent("synthetic.realm")
        let run=UUID().uuidString
        let types:[ObjectBase.Type]=[RealmManualDialoguePerson.self,
                                    RealmManualDialogueChapterAssignments.self]
        try autoreleasepool {
            let old=try Realm(configuration:.init(fileURL:file,schemaVersion:37,objectTypes:types+[LegacyPhaseReceiptFixture.self]))
            try old.write {
                let person=RealmManualDialoguePerson();person.id="confirmed-cast";person.novelID="fixture";person.name="人物";old.add(person)
                let page=RealmManualDialogueChapterAssignments()
                page.id="chapter";page.novelID="fixture";page.chapterNumber=1;page.payload=Data([1,2,3]);old.add(page)
                let pending=RealmManualDialoguePerson();pending.id="old-pending";pending.novelID="fixture";pending.aiReviewState="pending";old.add(pending)
                let rejected=RealmManualDialoguePerson();rejected.id="old-rejected";rejected.novelID="fixture";rejected.aiReviewState="rejected";old.add(rejected)
                try FixedChapterDialogueAssignments.put(old,novelID:"fixture",chapter:2,
                    .init(bodyHash:ManualDialogueDetector.hash("sample"),entries:[
                        .init(location:0,length:1,kind:"normal",personID:"",speakerID:""),
                        .init(location:1,length:1,kind:"person",personID:pending.id,speakerID:"",reviewState:"pending"),
                        .init(location:2,length:1,kind:"person",personID:rejected.id,speakerID:"",reviewState:"rejected")
                    ]))
                let cursor=LegacyPhaseReceiptFixture()
                XCTAssertEqual(cursor.objectSchema.className,"RealmManualDialogueAIPhaseReceipt")
                cursor.id="direct-progress:"+AIAnalysisSnapshot.digest("fixture");cursor.novelID="fixture";cursor.runID=run;cursor.disposition="direct-progress";cursor.ruleIdentity="japanese";old.add(cursor)
            }
        }
        let realm=try Realm(configuration:.init(fileURL:file,schemaVersion:RealmUtil.currentSchemaVersion,
                                               migrationBlock:RealmUtil.MigrateFunc,objectTypes:types+[RealmManualDialogueDirectCursor.self]))
        XCTAssertEqual(realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"confirmed-cast")?.name,"人物")
        XCTAssertEqual(realm.object(ofType:RealmManualDialogueChapterAssignments.self,forPrimaryKey:"chapter")?.payload,Data([1,2,3]))
        XCTAssertFalse(realm.schema.objectSchema.contains{$0.className=="RealmManualDialogueAIPhaseReceipt"})
        XCTAssertNil(realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"old-pending"))
        XCTAssertNil(realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"old-rejected"))
        XCTAssertEqual(try FixedChapterDialogueAssignments.read(realm,novelID:"fixture",chapter:2)?.entries.map(\.location),[0])
        XCTAssertEqual(realm.object(ofType:RealmManualDialogueDirectCursor.self,forPrimaryKey:"fixture")?.runID,run)
    }

    @MainActor func testDirectPublicationAllModesIsCanonicalAndReplaySafe() throws {
        for phases: AIBatchPhases in [.peopleOnly, .dialogueOnly, .both] {
            let novel = "synthetic-direct-" + UUID().uuidString
            let text = "アカリが来た。「一つ目」 次郎が言った。「二つ目」"
            let rule = DialogueDetectionRule.japanese
            let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString,
                                                    schemaVersion: RealmUtil.currentSchemaVersion))
            let existing = RealmManualDialoguePerson()
            existing.novelID = novel; existing.name = "次郎"
            let body = NovelSpeaker.Story(url: "", subtitle: "", content: text, novelID: novel,
                                          chapterNumber: 1, downloadDate: Date())
            try db.write {
                let n = RealmNovel()
                n.novelID = novel; n.type = .UserCreated; n.dialogueDetectionRuleRaw = rule.rawValue
                db.add(n); db.add(existing)
                RealmStoryBulk.SetStoryWith(realm: db, story: body)
            }
            let snapshot = try AIAnalysisRealmStore.snapshot(realm: db, novelID: novel, chapter: 1)
            let first = try XCTUnwrap(snapshot.quotes.first)
            let second = try XCTUnwrap(snapshot.quotes.last)
            XCTAssertNotEqual(first.id, second.id)
            let candidate = AIBatchPerson(id: UUID().uuidString, name: "アカリ", evidence: "アカリが来た")
            var draft = try AIBatchDraft.begin(first: 1, last: 1, source: snapshot, rule: rule.rawValue,
                connectionID: UUID().uuidString, identity: String(repeating: "b", count: 64), phases: phases)
            draft.directRunID = UUID().uuidString
            try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:draft)}
            draft.pages[0].newPeople = phases.extractsPeople ? [candidate] : []
            if phases.infersSpeakers {
                // User edited one line while the request was in flight.
                try db.write {
                    try FixedChapterDialogueAssignments.edit(db, novelID: novel, chapter: 1, expectedBodyHash: snapshot.hash,
                                                             ranges: [second.range], kind: "normal")
                }
                draft.pages[0].dialogue = .init(quotes: [
                    .init(id: first.id, personID: phases.extractsPeople ? candidate.id : existing.id),
                    .init(id: second.id, personID: existing.id)
                ])
            }
            let result = try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db, draft: draft)}
            XCTAssertEqual(result.newPeople, phases.extractsPeople ? 1 : 0)
            XCTAssertEqual(result.assignments, phases.infersSpeakers ? 1 : 0)
            if phases.extractsPeople {
                XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidate.id)?.aiReviewState, "")
                let person=try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidate.id))
                XCTAssertTrue(ManualDialogueAIReview.isUnconfirmed(person.aiReviewOrigin))
                XCTAssertEqual(person.record["aiReviewOrigin"] as? String,person.aiReviewOrigin)
            }
            let before = try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1)
            if phases.infersSpeakers {
                XCTAssertEqual(before?.entries.first(where: {$0.range == second.range})?.kind, "normal")
                XCTAssertEqual(before?.entries.first(where: {$0.range == first.range})?.reviewOrigin,ManualDialogueAIReview.assignmentOrigin)
                XCTAssertEqual(before?.entries.first(where: {$0.range == first.range})?.personID,
                               phases.extractsPeople ? candidate.id : existing.id)
            } else { XCTAssertNil(before) }
            XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).count, 1)

            // Crash after the Realm commit but before deleting the old disk
            // checkpoint. Deliberate edits must still survive cached replay.
            try db.write {
                if let inserted = db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidate.id) {db.delete(inserted)}
                if phases.infersSpeakers {
                    try FixedChapterDialogueAssignments.edit(db, novelID: novel, chapter: 1, expectedBodyHash: snapshot.hash,
                                                             ranges: [first.range], kind: nil)
                }
            }
            let afterHandEdit = try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1)
            XCTAssertEqual(try db.write { try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db, draft: draft) }, .init())
            XCTAssertNil(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidate.id))
            XCTAssertEqual(try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1), afterHandEdit)
            XCTAssertNoThrow(try ManualDialogueStore.requireNoLocalAIReviewBeforeCopy(db))
            let dest = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString,
                                                       schemaVersion: RealmUtil.currentSchemaVersion))
            try ManualDialogueStore.copy(from: db, to: dest)
            XCTAssertEqual(dest.objects(RealmManualDialogueDirectCursor.self).first?.runID, draft.directRunID)
            let editedBody = NovelSpeaker.Story(url: "", subtitle: "", content: text + "追記。", novelID: novel,
                                                chapterNumber: 1, downloadDate: Date())
            try db.write { try FixedChapterDialogueAssignments.saveLocallyEditedStory(db, story: editedBody) }
            XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).count, 1)
            try db.write { ManualDialogueStore.removeNovel(realm: db, novelID: novel) }
            XCTAssertTrue(db.objects(RealmManualDialogueDirectCursor.self).isEmpty)
        }
    }

    @MainActor func testDirectPublicationKeepsEarlierPhaseAndCompletesExplicitZero() throws {
        let novel = "synthetic-direct-partial-" + UUID().uuidString
        let rule = DialogueDetectionRule.japanese
        let text = "アカリが来た。「一つ目」"
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString,
                                                schemaVersion: RealmUtil.currentSchemaVersion))
        func story(_ text: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: text, novelID: novel,
                  chapterNumber: 1, downloadDate: Date())
        }
        try db.write {
            let n = RealmNovel()
            n.novelID = novel; n.type = .UserCreated; n.dialogueDetectionRuleRaw = rule.rawValue
            db.add(n); RealmStoryBulk.SetStoryWith(realm: db, story: story(text))
        }
        let snap = try AIAnalysisRealmStore.snapshot(realm: db, novelID: novel, chapter: 1)
        var draft = try AIBatchDraft.begin(first: 1,last: 1,source: snap,rule: rule.rawValue,
                       connectionID: UUID().uuidString,identity: String(repeating:"a",count:64),phases:.both)
        draft.directRunID = UUID().uuidString
        try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:draft)}
        draft.pages[0].newPeople = [] // a real empty extraction; no person record
        XCTAssertEqual(try db.write { try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db,draft:draft) }, .init())
        XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).first?.phase, AIAnalysisMode.people.rawValue)
        draft.pages[0].dialogue = .init(quotes:snap.quotes.map{.init(id:$0.id,personID:nil)})
        try db.write {RealmStoryBulk.SetStoryWith(realm: db, story: story("追記。" + text))}
        XCTAssertThrowsError(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db,draft:draft)})
        XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).first?.phase, AIAnalysisMode.people.rawValue)
        XCTAssertNil(try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1))
        try db.write {RealmStoryBulk.SetStoryWith(realm: db, story: story(text))}
        XCTAssertEqual(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db,draft:draft)}, .init())
        XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).first?.phase, AIAnalysisMode.dialogue.rawValue)
        XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).count, 1)
        var next = try AIBatchDraft.begin(first: 1,last: 1,source: snap,rule: rule.rawValue,
                       connectionID: UUID().uuidString,identity: String(repeating:"a",count:64),phases:.both)
        next.directRunID = UUID().uuidString
        try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:next)}
        XCTAssertThrowsError(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm:db,draft:draft)})
        XCTAssertEqual(db.objects(RealmManualDialogueDirectCursor.self).first?.runID, next.directRunID)
    }
}
#endif

extension AIReviewCloudBoundaryTests {
    func testCanonicalPersonReviewOriginSurvivesReceiveAndExplicitConfirmation() throws {
        let config=Realm.Configuration(inMemoryIdentifier:UUID().uuidString,
            schemaVersion:RealmUtil.currentSchemaVersion,objectTypes:[RealmManualDialoguePerson.self])
        let receiving=try Realm(configuration:config)
        let sync=ManualDialoguePersonSyncObject(configuration:config)
        let person=RealmManualDialoguePerson();person.novelID="fixture";person.name="次郎"
        person.replaceAliases(["船長"]);person.speakerID="fictional-voice"
        ManualDialogueAIReview.markPerson(person,chapter:1,hash:ManualDialogueDetector.hash("次郎が来た。"))
        let incoming=person.record
        try sync.apply(record:incoming);receiving.refresh()
        let saved=try XCTUnwrap(receiving.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:person.id))
        XCTAssertEqual(saved.aiReviewOrigin,person.aiReviewOrigin)
        XCTAssertTrue(ManualDialogueAIReview.isUnconfirmed(ManualDialogueAIReview.checkedPersonOrigin(saved.aiReviewOrigin,person:saved)))
        ManualDialogueAIReview.confirmPerson(person)
        XCTAssertEqual(person.record["aiReviewOrigin"] as? String,"")
        try sync.apply(record:person.record);receiving.refresh()
        XCTAssertEqual(saved.aiReviewOrigin,"")
        XCTAssertEqual(saved.speakerID,"fictional-voice")
        XCTAssertEqual(Array(saved.aliases),["船長"])
    }

    func testCanonicalAliasesDurableReceiveAndExplicitClear() throws {
        let db = try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,
            schemaVersion:RealmUtil.currentSchemaVersion,objectTypes:[RealmManualDialoguePerson.self]))
        let row=RealmManualDialoguePerson(); row.name="花子"; row.novelID="synthetic-alias-wire"
        row.aliases.append(objectsIn:["花さん"])
        try db.write {db.add(row)}
        let sync = ManualDialoguePersonSyncObject(configuration:db.configuration)
        var emitted = 0
        sync.pipeToEngine = {_,_ in emitted += 1}
        sync.registerLocalDatabase()
        let schema=Set(row.objectSchema.properties.map(\.name))
        XCTAssertTrue(schema.contains("aliases")); XCTAssertFalse(schema.contains("aliasesJSON"))
        let old=row.record
        XCTAssertEqual(old["aliasesJSON"] as? String,"[\"花さん\"]")
        old["aliasesJSON"]=nil
        try sync.apply(record:old)
        db.refresh()
        XCTAssertEqual(Array(row.aliases),["花さん"])
        old["aliasesJSON"]="broken"
        XCTAssertThrowsError(try sync.apply(record:old))
        XCTAssertEqual(Array(row.aliases),["花さん"])
        old["aliasesJSON"]="[]"
        try sync.apply(record:old)
        db.refresh()
        XCTAssertTrue(row.aliases.isEmpty)
        XCTAssertEqual(row.record["aliasesJSON"] as? String,"[]")
        XCTAssertEqual(emitted,0)
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor func testCanonicalAIReviewRejectsOnlyUntouchedResultsAndLeavesRetryPossible() throws {
        let id="ai-review-"+UUID().uuidString
        let db=try Realm(configuration:.init(inMemoryIdentifier:id,schemaVersion:RealmUtil.currentSchemaVersion))
        let rule=DialogueDetectionRule.japanese
        let texts=["次郎が来た。「第一」「第二」「第三」","次郎が続けた。「第四」「第五」"]
        let hash=texts.map(ManualDialogueDetector.hash)
        let quotes=texts.map{ManualDialogueDetector.candidates($0,rule:rule).map(\.range)}
        let human=RealmManualDialoguePerson(),shared=RealmManualDialoguePerson(),edited=RealmManualDialoguePerson()
        let novel=RealmNovel();novel.novelID=id;novel.type = .UserCreated
        novel.dialogueDetectionRuleRaw=rule.rawValue
        novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:id,chapterNumber:2)
        func seedPerson(_ person: RealmManualDialoguePerson, name:String, ai:Bool) {
            person.name=name;person.novelID=id
            if ai {ManualDialogueAIReview.markPerson(person,chapter:1,hash:hash[0])}
            db.add(person)
        }
        func seedAI(_ chapter:Int,_ quote:Int,_ person:RealmManualDialoguePerson)throws {
            let range=quotes[chapter-1][quote]
            var row=ManualDialogueAssignment()
            row.novelID=id;row.chapterNumber=chapter;row.contentHash=hash[chapter-1]
            row.kind="person";row.personID=person.id;row.aiReviewOrigin=ManualDialogueAIReview.assignmentOrigin
            row.location=range.location;row.length=range.length
            try FixedChapterDialogueAssignments.append(db,[row])
        }
        func preview(_ range:ClosedRange<Int>)throws->ManualDialogueAIReview.Preview {
            try ManualDialogueAIReview.preview(realm:db,novelID:id,chapters:range)
        }
        try db.write {
            db.add(novel)
            for (index,text) in texts.enumerated() {
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:id,chapterNumber:index+1,downloadDate:Date()))
            }
            seedPerson(human,name:"手動人物",ai:false)
            seedPerson(shared,name:"次郎",ai:true)
            seedPerson(edited,name:"編集する人物",ai:true)
            try seedAI(1,0,shared);try seedAI(1,1,edited);try seedAI(2,0,shared);try seedAI(2,1,human)
            try ManualDialogueStore.setDialogueRanges(realm:db,novelID:id,chapter:1,hash:hash[0],
                ranges:[quotes[0][2]],kind:"person",personID:human.id,speakerID:"")
        }
        func hasPending()->Bool {
            let people=db.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState = ''",id)
            return ManualDialogueAIReview.hasPending(realm:db,novelID:id,people:people,
                assignments:FixedChapterDialogueAssignments.rows(db,novelID:id))
        }
        XCTAssertTrue(hasPending())
        let stale=try preview(1...1)
        XCTAssertEqual(stale.assignmentCount,2)
        XCTAssertEqual(stale.personCount,2)
        XCTAssertEqual(stale.retainedPersonCount,1)
        try db.write {
            // Simulate an old writer changing a person without clearing provenance.
            edited.speakerID="manually-changed"
        }
        XCTAssertThrowsError(try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:stale,accept:false)})
        let page2=try preview(2...2)
        XCTAssertEqual(page2.assignmentCount,2)
        let page1=try preview(1...1)
        XCTAssertEqual(page1.personCount,1)
        try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:page1,accept:false)}
        XCTAssertFalse(shared.isInvalidated)
        XCTAssertFalse(shared.isDeleted)
        XCTAssertFalse(ManualDialogueAIReview.isUnconfirmed(shared.aiReviewOrigin))
        XCTAssertFalse(edited.isInvalidated)
        let p1=try AIAnalysisRealmStore.snapshot(realm:db,novelID:id,chapter:1)
        XCTAssertFalse(p1.protects(quotes[0][0]))
        XCTAssertFalse(p1.protects(quotes[0][1]))
        XCTAssertTrue(p1.protects(quotes[0][2]))
        XCTAssertEqual(try preview(1...1).isEmpty,true)
        let pending=try preview(2...2)
        XCTAssertEqual(pending.assignmentCount,2)
        try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:pending,accept:false)}
        XCTAssertTrue(shared.isInvalidated || shared.isDeleted)
        XCTAssertFalse(edited.isInvalidated || edited.isDeleted)
        XCTAssertFalse(human.isInvalidated || human.isDeleted)
        // It is now possible to rerun AI on the rejected line, then preserve
        // that attribution permanently by accepting the scope.
        try db.write{try seedAI(2,0,human)}
        let accept=try preview(2...2)
        XCTAssertEqual(accept.assignmentCount,1)
        try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:accept,accept:true)}
        XCTAssertTrue(try preview(2...2).isEmpty)
        XCTAssertFalse(hasPending())
        let p2=try AIAnalysisRealmStore.snapshot(realm:db,novelID:id,chapter:2)
        XCTAssertTrue(p2.protects(quotes[1][0]))
        XCTAssertEqual(try FixedChapterDialogueAssignments.read(db,novelID:id,chapter:2)?.entries.first?.reviewOrigin,nil)

        let held=RealmManualDialoguePerson()
        try db.write{seedPerson(held,name:"別ページに参照",ai:true);try seedAI(2,1,held)}
        XCTAssertTrue(hasPending())
        let later=try preview(1...1)
        XCTAssertEqual(later.retainedPersonCount,1)
        try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:later,accept:false)}
        XCTAssertFalse(held.isInvalidated || held.isDeleted)
        try db.write{try ManualDialogueStore.clearDialogueRanges(realm:db,novelID:id,chapter:2,hash:hash[1],ranges:[quotes[1][1]])}
        XCTAssertTrue(held.isInvalidated || held.isDeleted)
        XCTAssertFalse(hasPending())
        let stalePerson=RealmManualDialoguePerson()
        try db.write {
            seedPerson(stalePerson,name:"古い本文の人物",ai:false)
            ManualDialogueAIReview.markPerson(stalePerson,chapter:1,hash:String(repeating:"0",count:64))
        }
        XCTAssertFalse(hasPending())
        let currentPerson=RealmManualDialoguePerson()
        try db.write{seedPerson(currentPerson,name:"抽出された未使用人物",ai:true)}
        XCTAssertTrue(hasPending())
        XCTAssertEqual(try FixedChapterDialogueAssignments.read(db,novelID:id,chapter:2)?
            .entries.first(where:{$0.range==quotes[1][1]})?.kind,"clear")
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor func testAliasSuggestionsInOrdinaryDirectPeopleRunNeverAutoMerge() throws {
        let novel="synthetic-alias-review-"+UUID().uuidString, rule=DialogueDetectionRule.japanese
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let one=RealmManualDialoguePerson(),two=RealmManualDialoguePerson()
        let body="ミナは『ミー』と呼ばれていた。"
        try db.write {
            let book=RealmNovel()
            book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            one.novelID=novel;one.name="ミナ";two.novelID=novel;two.name="別のミナ"
            db.add(book);db.add(one);db.add(two)
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        let snapshot=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1)
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:body.utf16.count),targets:[])
        let old=try AIAnalysisParser.parse(#"{"people":[]}"#,snapshot:snapshot,mode:.people,chunk:chunk,sequence:0)
        XCTAssertNil(old.aliasSuggestions)
        var draft=try AIBatchDraft.begin(first:1,last:1,source:snapshot,rule:rule.rawValue,connectionID:UUID().uuidString,identity:"alias",phases:.peopleOnly)
        draft.directRunID=UUID().uuidString
        try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:draft)}
        let json:[String:Any]=["people":[],"alias_suggestions":[
            ["person_id":one.id,"name":"ミー","evidence":body],
            ["person_id":two.id,"name":"ミー","evidence":body],
            ["person_id":"not-a-dictionary-id","name":"ミー","evidence":body],
            ["person_id":one.id,"name":"ミー","evidence":"引用の改変"],
            ["person_id":one.id,"name":"ミー","evidence":body]
        ]]
        let response=String(decoding:try JSONSerialization.data(withJSONObject:json),as:UTF8.self)
        let parsed=try AIAnalysisParser.parse(response,snapshot:snapshot,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(parsed.aliasSuggestions?.count,2)
        draft.pages[0].newPeople=[]
        draft.pages[0].aliasSuggestions=parsed.aliasSuggestions
        let result=try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm:db,draft:draft)}
        XCTAssertEqual(result.newPeople,0)
        let rows=AIAnalysisRealmStore.aliasReviews(realm:db,novelID:novel)
        XCTAssertEqual(Set(rows.map{$0.suggestion.personID}),Set([one.id,two.id]))
        XCTAssertTrue(rows.allSatisfy{$0.verifies(in:snapshot)})
        XCTAssertTrue(one.aliases.isEmpty);XCTAssertTrue(two.aliases.isEmpty)
        try db.write {one.name="改名済み"}
        _=try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm:db,draft:draft)}
        let renamed=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:1)
        XCTAssertEqual(rows.filter{$0.verifies(in:renamed)}.map{$0.suggestion.personID},[two.id])
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor func testSelectiveRejectionConvergesAcrossPageOrderAndRealmReopen() throws {
        let plans = [[17...17, 18...18], [18...18, 17...17], [17...18]]
        for plan in plans {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let config = Realm.Configuration(fileURL: folder.appendingPathComponent("review.realm"),
                                             schemaVersion: RealmUtil.currentSchemaVersion)
            let novelID = UUID().uuidString
            let sharedID = UUID().uuidString
            let adoptedID = UUID().uuidString
            let first = "次郎とミナが来た。「第一」"
            let second = "次郎が続けた。「第二」「第三」"
            let rule = DialogueDetectionRule.japanese
            try autoreleasepool {
                let db = try Realm(configuration: config)
                try db.write {
                    let book = RealmNovel()
                    book.novelID = novelID; book.type = .UserCreated
                    book.dialogueDetectionRuleRaw = rule.rawValue
                    book.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 18)
                    db.add(book)
                    for (page, body) in [(17, first), (18, second)] {
                        RealmStoryBulk.SetStoryWith(realm: db, story: .init(url: "", subtitle: "", content: body,
                            novelID: novelID, chapterNumber: page, downloadDate: Date()))
                    }
                    for (id, name) in [(sharedID, "次郎"), (adoptedID, "ミナ")] {
                        let person = RealmManualDialoguePerson()
                        person.id = id; person.novelID = novelID; person.name = name
                        ManualDialogueAIReview.markPerson(person, chapter: 17, hash: ManualDialogueDetector.hash(first))
                        db.add(person)
                        if id == adoptedID { ManualDialogueAIReview.confirmPerson(person) }
                    }
                    for (page, body) in [(17, first), (18, second)] {
                        let quotes = ManualDialogueDetector.candidates(body, rule: rule)
                        let range = try XCTUnwrap(quotes.first?.range)
                        var row = ManualDialogueAssignment()
                        row.novelID = novelID; row.chapterNumber = page; row.contentHash = ManualDialogueDetector.hash(body)
                        row.kind = "person"; row.personID = sharedID
                        row.aiReviewOrigin = ManualDialogueAIReview.assignmentOrigin
                        row.location = range.location; row.length = range.length
                        try FixedChapterDialogueAssignments.append(db, [row])
                        if page == 18 {
                            try ManualDialogueStore.setDialogueRanges(realm: db, novelID: novelID, chapter: page,
                                hash: row.contentHash, ranges: [try XCTUnwrap(quotes.last?.range)],
                                kind: "person", personID: adoptedID, speakerID: "")
                        }
                    }
                }
            }
            for (i, scope) in plan.enumerated() {
                try autoreleasepool {
                    let db = try Realm(configuration: config)
                    let review = try ManualDialogueAIReview.preview(realm: db, novelID: novelID, chapters: scope)
                    XCTAssertEqual(review.assignmentCount, scope.count)
                    try db.write { try ManualDialogueAIReview.resolve(realm: db, expected: review, accept: false) }
                    if i == 0, plan.count == 2 {
                        let person = try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: sharedID))
                        XCTAssertFalse(person.isDeleted)
                        XCTAssertEqual(ManualDialogueAIReview.isUnconfirmed(person.aiReviewOrigin), scope.lowerBound == 18)
                        let remaining = scope.lowerBound == 17 ? 18 : 17
                        XCTAssertTrue(try FixedChapterDialogueAssignments.read(db, novelID: novelID, chapter: remaining)?
                            .entries.contains(where: { $0.personID == sharedID }) == true)
                    }
                }
            }
            try autoreleasepool {
                let db = try Realm(configuration: config)
                XCTAssertFalse(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: sharedID)
                    .map { !$0.isDeleted } ?? false, "\(plan)")
                let adopted = try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: adoptedID))
                XCTAssertFalse(adopted.isDeleted)
                XCTAssertEqual(adopted.aiReviewOrigin, "")
                XCTAssertEqual(try FixedChapterDialogueAssignments.read(db, novelID: novelID, chapter: 17)?.entries.count, 0)
                XCTAssertEqual(try FixedChapterDialogueAssignments.read(db, novelID: novelID, chapter: 18)?.entries.map(\.personID), [adoptedID])
                XCTAssertTrue(try ManualDialogueAIReview.preview(realm: db, novelID: novelID, chapters: 17...18).isEmpty)
            }
        }
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor func testBatchPlanAndProviderSkipManualClearButRetryRejectedAI() async throws {
        final class Provider: AITextCompleting {
            var calls:[String]=[]
            let personID:String
            init(_ personID:String) { self.personID=personID }
            func complete(_ prompt:AIAnalysisPrompt) async throws -> String {
                let input=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any])
                let body=try XCTUnwrap(input["page_text"] as? String)
                let targets=input["targets"] as? [[String:Any]]
                calls.append(body + (targets == nil ? ":people" : ":dialogue"))
                guard let targets else{return #"{"people":[]}"#}
                let assignments=try targets.map{target in ["quote_id":try XCTUnwrap(target["quote_id"] as? String),"person_id":personID]}
                return String(decoding:try JSONSerialization.data(withJSONObject:["assignments":assignments]),as:UTF8.self)
            }
        }
        let rule=DialogueDetectionRule.japanese
        let novelID=UUID().uuidString
        let db=try Realm(configuration:.init(inMemoryIdentifier:novelID,schemaVersion:RealmUtil.currentSchemaVersion))
        let pages=["手動割当。「一」","手動解除。「二」","AIを却下。「三」"]
        let character=RealmManualDialoguePerson()
        character.name="ミナ";character.novelID=novelID
        func load(_ chapter:Int)throws->AIAnalysisSnapshot {
            try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:chapter)
        }
        try db.write {
            let novel=RealmNovel()
            novel.novelID=novelID;novel.type = .UserCreated;novel.dialogueDetectionRuleRaw=rule.rawValue
            novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novelID,chapterNumber:3)
            db.add(novel);db.add(character)
            for (offset,text) in pages.enumerated() {
                let page=offset+1
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novelID,chapterNumber:page,downloadDate:Date()))
                let range=try XCTUnwrap(ManualDialogueDetector.candidates(text,rule:rule).first?.range)
                let hash=ManualDialogueDetector.hash(text)
                if page <= 2 {
                    try ManualDialogueStore.setDialogueRanges(realm:db,novelID:novelID,chapter:page,hash:hash,ranges:[range],kind:"person",personID:character.id,speakerID:"")
                    if page==2 {try ManualDialogueStore.clearDialogueRanges(realm:db,novelID:novelID,chapter:page,hash:hash,ranges:[range])}
                } else {
                    var row=ManualDialogueAssignment()
                    row.novelID=novelID;row.chapterNumber=page;row.contentHash=hash
                    row.kind="person";row.personID=character.id;row.aiReviewOrigin=ManualDialogueAIReview.assignmentOrigin
                    row.location=range.location;row.length=range.length
                    try FixedChapterDialogueAssignments.append(db,[row])
                }
            }
        }
        let review=try ManualDialogueAIReview.preview(realm:db,novelID:novelID,chapters:3...3)
        XCTAssertEqual(review.assignmentCount,1)
        try db.write{try ManualDialogueAIReview.resolve(realm:db,expected:review,accept:false)}
        let draft=try AIBatchDraft.begin(first:1,last:3,source:load(1),rule:rule.rawValue,connectionID:UUID().uuidString,identity:"fixture")
        let provider=Provider(character.id)
        let plan=try draft.phasePlan(rule:rule.rawValue,load:load)
        XCTAssertTrue(provider.calls.isEmpty)
        XCTAssertEqual(try AIAnalysisRealmStore.consentPhasePlan(realm:db,draft:draft,rule:rule.rawValue),plan)
        XCTAssertEqual(plan.notNeeded,[.init(chapter:1,mode:.dialogue),.init(chapter:2,mode:.dialogue)])
        XCTAssertEqual(plan.remaining,[.init(chapter:1,mode:.people),.init(chapter:2,mode:.people),.init(chapter:3,mode:.people),.init(chapter:3,mode:.dialogue)])
        let result=try await AIBatchRunner.run(draft,load:load,rule:{rule.rawValue},client:provider,context:8192,checkpoint:{_ in}){_,_ in}
        XCTAssertTrue(result.complete)
        XCTAssertEqual(provider.calls,[pages[0]+":people",pages[1]+":people",pages[2]+":people",pages[2]+":dialogue"])
        XCTAssertEqual(try FixedChapterDialogueAssignments.read(db,novelID:novelID,chapter:2)?.entries.first?.kind,"clear")
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor func testConsentPreparationFor910StoredPages() throws {
        let novelID="consent-910-"+UUID().uuidString
        let config=Realm.Configuration(inMemoryIdentifier:novelID,schemaVersion:RealmUtil.currentSchemaVersion)
        let db=try Realm(configuration:config)
        let rule=DialogueDetectionRule.japanese
        let pageText=String(repeating:"船は静かな海に浮かんでいた。風の音が遠くで聞こえる。",count:80)
        let pages=(1...910).map{page in
            Story(url:"",subtitle:"",content:pageText+(page%3 == 0 ? "":("「"+String(page)+"ページのセリフ」")),novelID:novelID,chapterNumber:page,downloadDate:Date())
        }
        try db.write {
            let novel=RealmNovel()
            novel.novelID=novelID;novel.type = .UserCreated;novel.dialogueDetectionRuleRaw=rule.rawValue
            novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novelID,chapterNumber:910)
            db.add(novel)
            for i in 1...30 {
                let person=RealmManualDialoguePerson()
                person.novelID=novelID;person.name="人物"+String(i);db.add(person)
            }
            RealmStoryBulk.SetStoryArrayWith_new2(realm:db,novelID:novelID,storyArray:pages)
        }
        func load(_ chapter:Int)throws->AIAnalysisSnapshot {
            try autoreleasepool {try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:chapter,includeVoiceOnly:true)}
        }
        let initial=try AIBatchDraft.begin(first:1,last:910,source:load(1),rule:rule.rawValue,connectionID:UUID().uuidString,identity:"fake")
        let start=ProcessInfo.processInfo.systemUptime
        let baseline=try initial.phasePlan(rule:rule.rawValue,load:load)
        let elapsed=ProcessInfo.processInfo.systemUptime-start
        let fastStart=ProcessInfo.processInfo.systemUptime
        let fast=try AIAnalysisRealmStore.consentPhasePlan(realm:db,draft:initial,rule:rule.rawValue)
        let fastElapsed=ProcessInfo.processInfo.systemUptime-fastStart
        print("AI_CONSENT_910 baseline="+String(elapsed)+"s optimized="+String(fastElapsed)+"s")
        XCTAssertEqual(fast,baseline)
        XCTAssertEqual(baseline.remaining.count,1517)
        XCTAssertEqual(baseline.notNeeded.count,303)
    }
}

extension AIReviewCloudBoundaryTests {
    @MainActor private final class PeopleCompletionFixtureClient:AITextCompleting {
        var requests=0
        func complete(_ prompt:AIAnalysisPrompt)async throws->String {
            requests += 1
            if prompt.user.contains("失敗予定") {throw AIAnalysisError.quota}
            return #"{"people":[]}"#
        }
    }

    @MainActor func testSuccessfulEmptyExtractionMarkerSkipsExactBodyButFailureDoesNot() async throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel="synthetic-people-completion-"+UUID().uuidString,rule=DialogueDetectionRule.japanese.rawValue
        try db.write {
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule;db.add(book)
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:"静かな部屋。",novelID:novel,chapterNumber:1,downloadDate:Date()))
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:"失敗予定のページ。",novelID:novel,chapterNumber:2,downloadDate:Date()))
        }
        let load:(Int)throws->AIAnalysisSnapshot={try AIAnalysisRealmStore.snapshot(realm:db,novelID:novel,chapter:$0)}
        let original=try load(1), second=try load(2)
        var draft=try AIBatchDraft.begin(first:1,last:2,source:original,rule:rule,connectionID:UUID().uuidString,identity:"completion",phases:.peopleOnly)
        draft.directRunID=UUID().uuidString
        try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:draft)}
        let client=PeopleCompletionFixtureClient()
        do {
            _=try await AIBatchRunner.run(draft,load:load,rule:{rule},client:client,context:8192,checkpoint:{value in
                try db.write {_ = try AIAnalysisRealmStore.applyDirectCompletedPhases(realm:db,draft:value)}
            },progress:{_,_ in})
            XCTFail("Expected synthetic failure on the second page")
        } catch let failure as AIAnalysisError {XCTAssertEqual(failure,.quota)}
        XCTAssertEqual(client.requests,2)
        XCTAssertTrue(ManualDialoguePeopleCompletion.matches(db,novelID:novel,chapter:1,hash:original.hash,rule:rule))
        XCTAssertFalse(ManualDialoguePeopleCompletion.matches(db,novelID:novel,chapter:2,hash:second.hash,rule:rule))
        XCTAssertEqual(try AIAnalysisRealmStore.completedPeoplePages(realm:db,novelID:novel,range:1...2,rule:rule),[1])
        XCTAssertEqual(try AIAnalysisRealmStore.completedPeoplePages(realm:db,novelID:novel,range:2...2,rule:rule),[])
        let plan=try AIAnalysisRealmStore.consentPhasePlan(realm:db,draft:draft,rule:rule)
        XCTAssertEqual(plan.earlierPeoplePages,[1])
        XCTAssertEqual(plan.remaining,[.init(chapter:2,mode:.people)])
        draft.skipEarlierPeopleExtraction=false
        XCTAssertEqual(try AIAnalysisRealmStore.consentPhasePlan(realm:db,draft:draft,rule:rule).remaining.map(\.chapter),[1,2])
        let record=try XCTUnwrap(db.objects(RealmManualDialoguePeopleCompletion.self).first?.record)
        XCTAssertEqual(record["stamp"] as? String,original.hash+"|"+rule)
        XCTAssertEqual(record.recordID.recordName,FixedChapterDialogueAssignments.key(novelID:novel,chapter:1))
        try db.write {
            try FixedChapterDialogueAssignments.saveLocallyEditedStory(db,story:.init(url:"",subtitle:"",content:"本文が変わりました。",novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        XCTAssertTrue(db.objects(RealmManualDialoguePeopleCompletion.self).filter("isDeleted == false").isEmpty)
        XCTAssertEqual(try AIAnalysisRealmStore.completedPeoplePages(realm:db,novelID:novel,range:1...2,rule:rule),[])
    }
}
