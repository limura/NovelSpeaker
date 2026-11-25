import CloudKit
import Foundation
import IceCream
import RealmSwift
import XCTest
import UIKit
import SZTextView
@testable import NovelSpeaker

final class AIReviewCloudBoundaryTests: XCTestCase {
    @MainActor func testJournalSyncRejectsSuspendedCallbacksAfterAccountReturns() async throws {
        final class Stub:Boundary.Transport {
            let waitOnSend:Bool,entered:XCTestExpectation,record:CKRecord
            var suspend=true
            var callback:CheckedContinuation<Void,Never>?
            init(waitOnSend:Bool,entered:XCTestExpectation,record:CKRecord){self.waitOnSend=waitOnSend;self.entered=entered;self.record=record}
            func verifyDeployment() async throws {}
            private func gate()async {
                guard suspend else{return}
                await withCheckedContinuation{continuation in callback=continuation;entered.fulfill()}
            }
            func send(_ records:[CKRecord])async throws->Set<CKRecord.ID> {
                if waitOnSend {await gate()}
                return Set(records.map(\.recordID))
            }
            func receive(after cursor:Data?)async throws->Boundary.TransportPage {
                if !waitOnSend {await gate()}
                return .init(records:[record],cursor:Data([2]),moreComing:false)
            }
            func resume(){let pending=callback;callback=nil;suspend=false;pending?.resume()}
        }
        let novel="synthetic-stale-session",text="甲。「一」",rule=DialogueDetectionRule.japanese
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let inbound=try Boundary.encode(.init(id:UUID(),body:.verifiedPhaseReceipt(page:page,mode:.people,proposalIDs:[])))
        for send in [true,false] {
            let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            defer{try? FileManager.default.removeItem(at:dir)}
            typealias Session=Boundary.LegacyRoutingPolicy.Session
            let a=Session(container:"fixture",environment:"Development",accountFingerprint:"A",generation:UUID())
            let b=Session(container:a.container,environment:a.environment,accountFingerprint:"B",generation:UUID())
            let freshA=Session(container:a.container,environment:a.environment,accountFingerprint:a.accountFingerprint,generation:UUID())
            var active=a
            let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:a.journalURL(in:dir))))
            if send {
                let range=try XCTUnwrap(ManualDialogueDetector.candidates(text,rule:rule).first?.range)
                try journal.enqueue([.init(id:UUID(),body:.humanClear(slot:.init(page:page,location:range.location,length:range.length)))])
            }
            let stub=Stub(waitOnSend:send,entered:expectation(description:send ? "Upload suspended":"Fetch suspended"),record:inbound)
            let old=Boundary.JournalSync(journal:journal,transport:stub,fence:try Boundary.IsolatedZoneLossFence(directory:dir,session:a),sessionIsCurrent:{active==a})
            let running=Task{@MainActor in try await old.synchronizeOnePage()}
            await fulfillment(of:[stub.entered],timeout:5)
            active=b;active=freshA;stub.resume()
            do{_ = try await running.value;XCTFail("stale success")}catch{XCTAssertEqual(error as? Boundary.JournalSync.Failure,.staleSession)}
            XCTAssertNil(journal.cursor)
            XCTAssertEqual(try journal.outbound(limit:10).saves.count,send ? 1:0)
            let app=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            try app.write{
                app.add(book)
                RealmStoryBulk.SetStoryWith(realm:app,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            XCTAssertEqual(try journal.replayIntoIsolatedRealm(app).checkedReceipts,0)
            let current=Boundary.JournalSync(journal:journal,transport:stub,fence:try Boundary.IsolatedZoneLossFence(directory:dir,session:freshA),sessionIsCurrent:{active==freshA})
            _ = try await current.synchronizeOnePage()
            XCTAssertEqual(journal.cursor,Data([2]))
            XCTAssertTrue(try journal.outbound(limit:10).saves.isEmpty)
            XCTAssertEqual(try journal.replayIntoIsolatedRealm(app).checkedReceipts,1)
        }
    }

    @MainActor func testDebugBatchClearUsesOrdinaryMutationAndStagesOnlyChosenSlotsAtomically() throws {
        typealias Intent=Boundary.IsolatedOutboundIntent
        try XCTSkipUnless(Intent.isolatedClearEnabled)
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel="synthetic-batch-clear",text="😀甲。「一」 乙。「二」 丙。「三」",rule=DialogueDetectionRule.japanese
        let ranges=ManualDialogueDetector.candidates(text,rule:rule).map(\.range)
        XCTAssertEqual(ranges.count,3)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        var originals:[String]=[]
        try db.write{
            db.add(book)
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            for (i,range) in ranges.enumerated(){
                let row=RealmManualDialogueAssignment()
                row.novelID=novel;row.chapterNumber=1;row.contentHash=page.contentHash
                row.location=range.location;row.length=range.length;row.kind=i==1 ? "normal":"speaker"
                if i != 1 {row.speakerID="hand-\(i)"}
                originals.append(row.id);db.add(row)
            }
        }
        let session=Boundary.LegacyRoutingPolicy.Session(container:"fixture",environment:"Development",accountFingerprint:"synthetic",generation:UUID())
        let firstID=UUID(),secondID=UUID(),bad=NSRange(location:ranges[1].location+1,length:ranges[1].length)
        XCTAssertThrowsError(try db.write{
            try Intent.clearSelected(realm:db,page:page,ranges:[ranges[0],bad],ids:[ranges[0]:firstID,bad:secondID],known:.init(),captured:session,active:session)
        })
        XCTAssertEqual(Set(db.objects(RealmManualDialogueAssignment.self).map(\.id)),Set(originals))
        XCTAssertTrue(db.objects(RealmManualDialogueAutoGuard.self).isEmpty)
        XCTAssertTrue(db.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        func selected()throws {
            try Intent.clearSelected(realm:db,page:page,ranges:[ranges[0],ranges[1]],ids:[ranges[0]:firstID,ranges[1]:secondID],known:.init(),captured:session,active:session)
        }
        try db.write{try selected();try selected()}
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).map(\.id),[originals[2]])
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).first?.speakerID,"hand-2")
        let records=try db.objects(RealmManualDialogueAIOutboundIntent.self).map{try JSONDecoder().decode(Operation.self,from:$0.payload)}
        XCTAssertEqual(Set(records.map(\.id)),[firstID,secondID])
        let starts=records.compactMap{record -> Int? in if case .humanClear(let proof)=record.body{return proof.location};return nil}
        XCTAssertEqual(Set(starts),[ranges[0].location,ranges[1].location])
        XCTAssertEqual(db.objects(RealmManualDialogueAutoGuard.self).count,2)
        let later=RealmManualDialogueAssignment();later.novelID=novel;later.chapterNumber=1;later.contentHash=page.contentHash
        later.location=ranges[0].location;later.length=ranges[0].length;later.kind="normal"
        try db.write{db.add(later);try selected()}
        XCTAssertFalse(later.isInvalidated,"A replay cannot undo a newer hand edit")
        try db.write{try ManualDialogueStore.clearDialogueRanges(realm:db,novelID:novel,chapter:1,hash:page.contentHash,ranges:[ranges[2]])}
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).map(\.id),[later.id])
        XCTAssertEqual(db.objects(RealmManualDialogueAIOutboundIntent.self).count,2,"Ordinary route is inactive for export")
    }

    @MainActor func testIsolatedHumanClearIntentRollsBackAndRestartsAcrossJournalCheckpoint() throws {
        enum Interrupted:Error{case process}
        typealias Session=Boundary.LegacyRoutingPolicy.Session
        typealias Intent=Boundary.IsolatedOutboundIntent
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:dir)}
        let a=Session(container:"fixture",environment:"Development",accountFingerprint:"account-a",generation:UUID())
        let b=Session(container:a.container,environment:a.environment,accountFingerprint:"account-b",generation:UUID())
        let restart=Session(container:a.container,environment:a.environment,accountFingerprint:a.accountFingerprint,generation:UUID())
        var active=a
        let config=Boundary.Journal.configuration(fileURL:try a.journalURL(in:dir))
        let wrongConfig=Boundary.Journal.configuration(fileURL:try b.journalURL(in:dir))
        let app=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel="synthetic-outbound",text="😀甲。「一」",rule=DialogueDetectionRule.japanese
        let range=try XCTUnwrap(ManualDialogueDetector.candidates(text,rule:rule).first?.range)
        let proof=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let clear=Operation(id:UUID(),body:.humanClear(slot:.init(page:proof,location:range.location,length:range.length)))
        let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        try app.write {
            app.add(book)
            RealmStoryBulk.SetStoryWith(realm:app,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        var unrelated=Boundary.Reducer()
        try unrelated.ingest(Boundary.encode(.init(id:UUID(),body:.humanClear(slot:.init(page:proof,location:range.location+1,length:range.length)))))
        func stage()throws{try Intent.stageHumanClear(clear,known:unrelated,realm:app,captured:a,active:active)}
        XCTAssertThrowsError(try app.write{try stage();throw Interrupted.process})
        XCTAssertTrue(app.objects(RealmManualDialogueAutoGuard.self).isEmpty)
        XCTAssertTrue(app.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        try app.write{try stage();try stage()}
        XCTAssertEqual(app.objects(RealmManualDialogueAutoGuard.self).count,1)
        let intent=try XCTUnwrap(app.objects(RealmManualDialogueAIOutboundIntent.self).first)
        XCTAssertEqual(app.objects(RealmManualDialogueAIOutboundIntent.self).count,1)
        XCTAssertFalse(intent.transferred)
        try autoreleasepool{
            let wrong=Boundary.Journal(realm:try Realm(configuration:wrongConfig))
            XCTAssertThrowsError(try Intent.transfer(app:app,journal:wrong,directory:dir,captured:a,active:{active})){
                XCTAssertEqual($0 as? Boundary.IntentFailure,.scope)
            }
            let journal=Boundary.Journal(realm:try Realm(configuration:config))
            XCTAssertThrowsError(try Intent.transfer(app:app,journal:journal,directory:dir,captured:a,active:{active},afterJournalCommit:{throw Interrupted.process}))
            XCTAssertEqual(try journal.outbound(limit:10).saves.count,1)
            XCTAssertFalse(intent.transferred)
        }
        try autoreleasepool {
            let journal=Boundary.Journal(realm:try Realm(configuration:config))
            XCTAssertThrowsError(try Intent.transfer(app:app,journal:journal,directory:dir,captured:a,active:{active},afterJournalCommit:{active=b})){
                XCTAssertEqual($0 as? Boundary.IntentFailure,.wrongSession)
            }
            XCTAssertFalse(intent.transferred)
            active=restart
            XCTAssertThrowsError(try Intent.transfer(app:app,journal:journal,directory:dir,captured:a,active:{active}))
            XCTAssertEqual(try Intent.transfer(app:app,journal:journal,directory:dir,captured:restart,active:{active}),1)
            XCTAssertTrue(intent.transferred)
            let saved=try journal.outbound(limit:10).saves
            XCTAssertEqual(try saved.map(Boundary.decode),[clear])
            try journal.acknowledge(saved.map(\.recordID));try journal.acknowledge(saved.map(\.recordID))
            XCTAssertTrue(try journal.outbound(limit:10).saves.isEmpty)
            XCTAssertEqual(try Intent.transfer(app:app,journal:journal,directory:dir,captured:restart,active:{active}),0)
        }
    }

    func testPrototypeJournalNamespaceKeepsCursorByAccountAndDeployment() throws {
        typealias Scope=Boundary.LegacyRoutingPolicy.Session
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:dir)}
        let a=Scope(container:"fixture-container",environment:"Development",accountFingerprint:"account/private",generation:UUID())
        let restart=Scope(container:a.container,environment:a.environment,accountFingerprint:a.accountFingerprint,generation:UUID())
        let b=Scope(container:a.container,environment:a.environment,accountFingerprint:"other-account",generation:UUID())
        let production=Scope(container:a.container,environment:"Production",accountFingerprint:a.accountFingerprint,generation:UUID())
        let otherContainer=Scope(container:"other-container",environment:a.environment,accountFingerprint:a.accountFingerprint,generation:UUID())
        let urls=try [a,restart,b,production,otherContainer].map{try $0.journalURL(in:dir)}
        XCTAssertEqual(urls[0],urls[1]);XCTAssertEqual(Set(urls).count,4)
        XCTAssertFalse(urls[0].lastPathComponent.contains("account"))
        XCTAssertThrowsError(try Scope(container:"",environment:a.environment,accountFingerprint:a.accountFingerprint,generation:UUID()).journalURL(in:dir))
        func open(_ url:URL)throws->Boundary.Journal {Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))}
        try autoreleasepool{try open(urls[0]).receive([],from:nil,advancingTo:Data([9]))}
        try autoreleasepool{
            XCTAssertEqual(try open(urls[1]).cursor,Data([9]))
            for url in urls.dropFirst(2){XCTAssertNil(try open(url).cursor)}
        }
    }

    @MainActor func testIsolatedDialogueReviewHookTargetsExactImportedPendingRows() throws {
        typealias Gate=Boundary.IsolatedBootstrapGate
        let novel="synthetic-review-action",body="太郎。「一」次郎。「二」",rule=DialogueDetectionRule.japanese
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let person=RealmManualDialoguePerson();person.novelID=novel;person.name="太郎"
        try db.write{
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            db.add(book);db.add(person)
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(body),ruleIdentity:rule.rawValue)
        let ranges=ManualDialogueDetector.candidates(body,rule:rule).map(\.range)
        XCTAssertEqual(ranges.count,2)
        let personID=try XCTUnwrap(UUID(uuidString:person.id)),ids=[UUID(),UUID()],proposalIDs=[UUID(),UUID()],receiptID=UUID()
        let records=try zip(ids,zip(proposalIDs,ranges)).map { id,source in
            try Boundary.encode(Operation(id:source.0,body:.proposal(.init(target:.assignment,id:id,novelID:novel,name:nil,
                personID:personID,chapter:1,slot:.init(page:page,location:source.1.location,length:source.1.length)))))
        }
        let receipt=try Boundary.encode(Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:proposalIDs)))
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let session=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let policy=Gate.VersionPolicy(deploymentSchema:2,minimumClient:2,localClient:2,allWritersCompatible:true)
        let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:session.journalURL(in:directory))))
        let gate=try Gate(journal:journal,directory:directory,session:session,policy:policy,activeSession:{session},activePolicy:{policy})
        try gate.receive(records+[receipt],from:nil,to:Data([1]),moreComing:false)
        XCTAssertTrue(try gate.replayIntoIsolatedRealm(db).deferred.isEmpty)
        let actions=try gate.dialogueReviewActions(realm:db)
        XCTAssertNil(ManualDialogueViewController.makeIsolatedPreview(realm:db,novelID:"unrelated"))
        let preview=try XCTUnwrap(ManualDialogueViewController.makeIsolatedPreview(realm:db,novelID:novel,actions:actions))
        preview.loadViewIfNeeded()
        XCTAssertEqual(preview.preparationCount,1)
        XCTAssertTrue((preview.navigationItem.rightBarButtonItems ?? []).isEmpty)
        func quoteText(_ view:UIView)->String? {
            if view.accessibilityIdentifier=="ManualDialogueDocument" {return (view as? UITextView)?.text}
            return view.subviews.lazy.compactMap(quoteText).first
        }
        let rendered=try XCTUnwrap(quoteText(preview.view))
        XCTAssertTrue(rendered.contains("一"));XCTAssertTrue(rendered.contains("二"))

        let first=Gate.DialogueReviewTarget(novelID:novel,chapter:1,contentHash:page.contentHash,range:ranges[0],rowID:ids[0].uuidString)
        let second=Gate.DialogueReviewTarget(novelID:novel,chapter:1,contentHash:page.contentHash,range:ranges[1],rowID:ids[1].uuidString)
        let wrong=Gate.DialogueReviewTarget(novelID:novel,chapter:1,contentHash:page.contentHash,range:ranges[0],rowID:ids[1].uuidString)
        XCTAssertTrue(actions.isAvailable(first));XCTAssertTrue(actions.isAvailable(second));XCTAssertFalse(actions.isAvailable(wrong))
        XCTAssertThrowsError(try actions.perform(wrong,false,UUID()))
        try actions.perform(first,true,UUID())
        try actions.perform(second,false,UUID())
        preview.refreshIsolatedPreview()
        XCTAssertEqual(preview.preparationCount,2)
        XCTAssertEqual(quoteText(preview.view),rendered)
        XCTAssertFalse(actions.isAvailable(first));XCTAssertFalse(actions.isAvailable(second))
        XCTAssertEqual(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:ids[0].uuidString)?.aiReviewState,"")
        XCTAssertEqual(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:ids[1].uuidString)?.aiReviewState,"rejected")
        XCTAssertEqual(db.objects(RealmManualDialogueAIOutboundIntent.self).count,2)
        XCTAssertFalse(person.isDeleted)
    }

    @MainActor func testForegroundReviewCoalescesAndRecoversOnlyAfterFreshTerminalPage() async throws {
        typealias Gate=Boundary.IsolatedBootstrapGate
        typealias Foreground=Boundary.IsolatedForegroundReview
        typealias Session=Boundary.LegacyRoutingPolicy.Session
        final class Transport:Boundary.Transport {
            let partial:CKRecord,entered:XCTestExpectation
            var seen:[Data?]=[],callback:CheckedContinuation<Boundary.TransportPage,Error>?
            init(_ record:CKRecord,_ entered:XCTestExpectation){self.partial=record;self.entered=entered}
            func verifyDeployment()async throws {}
            func send(_ records:[CKRecord])async throws->Set<CKRecord.ID>{XCTFail("Foreground must not send");return []}
            func receive(after cursor:Data?)async throws->Boundary.TransportPage {
                seen.append(cursor)
                if seen.count==1 {throw CKError(.changeTokenExpired)}
                if seen.count==2 {return .init(records:[partial],cursor:Data([1]),moreComing:true)}
                if seen.count==3 {return try await withCheckedThrowingContinuation{callback=$0;entered.fulfill()}}
                return .init(records:[],cursor:Data([3]),moreComing:false)
            }
            func resume(){let pending=callback;callback=nil;pending?.resume(returning:.init(records:[],cursor:Data([2]),moreComing:false))}
        }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let prior=Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let next=Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let other=Session(container:"test",environment:"Development",accountFingerprint:"B",generation:UUID())
        let policy=Gate.VersionPolicy(deploymentSchema:2,minimumClient:2,localClient:2,allWritersCompatible:true)
        let novel="synthetic-foreground",text="甲。「一」",rule=DialogueDetectionRule.japanese
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let receipt=try Boundary.encode(.init(id:UUID(),body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[])))
        for stale in [false,true] {
            let dir=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            var active=prior
            func journal(_ dir:URL,_ session:Session)throws->Boundary.Journal {
                Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:session.journalURL(in:dir))))
            }
            let old=try journal(dir,prior)
            let first=try Gate(journal:old,directory:dir,session:prior,policy:policy,activeSession:{active},activePolicy:{policy})
            try first.receive([],from:nil,to:Data([9]),moreComing:false)
            let queued=Operation(id:UUID(),body:.reject(proposalID:UUID()))
            try old.enqueue([queued])
            let id=UUID(),child=dir.appendingPathComponent(id.uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:child,withIntermediateDirectories:true)
            let staged=try journal(child,next)
            let entered=expectation(description:stale ? "stale final fetch":"final fetch")
            let transport=Transport(receipt,entered)
            let foreground=Foreground(gate:first,transport:transport){ _ in
                active=next
                let gate=try Gate(journal:staged,directory:child,session:next,policy:policy,activeSession:{active},activePolicy:{policy})
                return try Boundary.IsolatedJournalRecovery(directory:dir,stageID:id,oldJournal:old,gate:gate)
            }
            let app=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            try app.write {
                let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue;app.add(book)
                RealmStoryBulk.SetStoryWith(realm:app,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            let running=Task{@MainActor in try await foreground.foreground(session:prior,into:app)}
            await fulfillment(of:[entered],timeout:5)
            XCTAssertEqual(transport.seen,[Data([9]),nil,Data([1])])
            XCTAssertTrue(app.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
            XCTAssertTrue(try staged.outbound(limit:10).saves.isEmpty)
            let duplicate=try await foreground.foreground(session:next,into:app)
            XCTAssertEqual(duplicate,.coalesced)
            if stale {active=other}
            transport.resume()
            if stale {
                do{_ = try await running.value;XCTFail("stale foreground result applied")}
                catch{XCTAssertEqual(error as? Foreground.Failure,.staleSession)}
                XCTAssertTrue(app.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
                XCTAssertEqual(staged.cursor,Data([1]))
                XCTAssertTrue(try staged.outbound(limit:10).saves.isEmpty)
            } else {
                let outcome=try await running.value
                guard case .recovered(let report)=outcome else{XCTFail("recovery expected");continue}
                XCTAssertEqual(report.checkedReceipts,1)
                XCTAssertEqual(app.objects(RealmManualDialogueAIPhaseReceipt.self).count,1)
                XCTAssertEqual(try staged.outbound(limit:10).saves.map(Boundary.decode),[queued])
            }
            XCTAssertEqual(try old.outbound(limit:10).saves.map(Boundary.decode),[queued])
            XCTAssertEqual(old.cursor,Data([9]))
        }
    }

    @MainActor func testIsolatedJournalRecoveryRetainsOutboxAndSwitchesOnlyAfterCompleteBootstrap() throws {
        typealias Gate=Boundary.IsolatedBootstrapGate
        typealias Recovery=Boundary.IsolatedJournalRecovery
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:root)}
        let old=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let fresh=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let wrong=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"B",generation:UUID())
        var active=fresh
        let policy=Gate.VersionPolicy(deploymentSchema:2,minimumClient:2,localClient:2,allWritersCompatible:true)
        func open(_ url:URL)throws->Boundary.Journal{Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))}
        let original=try open(old.journalURL(in:root)),stageID=UUID()
        let child=root.appendingPathComponent(stageID.uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:child,withIntermediateDirectories:true)
        let stage=try open(fresh.journalURL(in:child))
        let gate=try Gate(journal:stage,directory:child,session:fresh,policy:policy,activeSession:{active},activePolicy:{policy})
        let recovery=try Recovery(directory:root,stageID:stageID,oldJournal:original,gate:gate)
        let observed=Operation(id:UUID(),body:.reject(proposalID:UUID()))
        let covered=Operation(id:UUID(),body:.reject(proposalID:UUID()))
        let notYetSent=Operation(id:UUID(),body:.reject(proposalID:UUID()))
        let oldCursor=Data([10]),a=Data([1]),b=Data([2]),c=Data([3])
        try original.receive([Boundary.encode(observed)],from:nil,advancingTo:oldCursor)
        try original.enqueue([covered,notYetSent])
        try gate.receive([Boundary.encode(covered)],from:nil,to:a,moreComing:true)
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        XCTAssertThrowsError(try recovery.replayActive(into:db))
        XCTAssertThrowsError(try recovery.finish()){XCTAssertEqual($0 as? Gate.Failure,.partial)}
        try gate.receive([],from:a,to:b,moreComing:false)
        XCTAssertThrowsError(try recovery.finish()){XCTAssertEqual($0 as? Recovery.Failure,.missingObserved)}
        XCTAssertNil(try recovery.activePointer())
        try gate.receive([Boundary.encode(observed)],from:b,to:c,moreComing:false)
        enum Interrupted:Error {case switchFile}
        XCTAssertThrowsError(try recovery.finish{throw Interrupted.switchFile})
        XCTAssertNil(try recovery.activePointer())
        XCTAssertThrowsError(try recovery.finish{active=wrong}){XCTAssertEqual($0 as? Recovery.Failure,.wrongLease)}
        active=fresh
        let final=try recovery.finish()
        XCTAssertEqual(try recovery.finish(),final)
        let reopened=try open(fresh.journalURL(in:child))
        let resumed=try Gate(journal:reopened,directory:child,session:fresh,policy:policy,activeSession:{active},activePolicy:{policy})
        let restored=try Recovery(directory:root,stageID:stageID,oldJournal:original,gate:resumed)
        XCTAssertEqual(try restored.activePointer(),final)
        XCTAssertNoThrow(try restored.replayActive(into:db))
        XCTAssertEqual(try reopened.outbound(limit:10).saves.map(Boundary.decode),[notYetSent])
        XCTAssertEqual(Set(try original.outbound(limit:10).saves.map{try Boundary.decode($0).id}),[covered.id,notYetSent.id])
        XCTAssertEqual(original.cursor,oldCursor)
        let d=Data([4]),e=Data([5]),f=Data([6])
        let secondObserved=Operation(id:UUID(),body:.reject(proposalID:UUID()))
        try resumed.receive([Boundary.encode(secondObserved)],from:c,to:d,moreComing:true)
        XCTAssertThrowsError(try restored.activePointer()) {XCTAssertEqual($0 as? Gate.Failure,.partial)}
        try resumed.receive([],from:d,to:e,moreComing:false)
        XCTAssertEqual(try restored.activePointer(),final)
        let afterAdvance=try open(fresh.journalURL(in:child))
        let sameLease=try Gate(journal:afterAdvance,directory:child,session:fresh,policy:policy,activeSession:{active},activePolicy:{policy})
        let afterRestart=try Recovery(directory:root,stageID:stageID,oldJournal:original,gate:sameLease)
        XCTAssertEqual(afterAdvance.cursor,e)
        XCTAssertEqual(try afterRestart.activePointer(),final)
        XCTAssertEqual(try afterRestart.finish(),final)
        XCTAssertNoThrow(try afterRestart.replayActive(into:db))
        XCTAssertEqual(try afterAdvance.outbound(limit:10).saves.map(Boundary.decode),[notYetSent])
        XCTAssertEqual(original.cursor,oldCursor)
        let zoneFence=try Boundary.IsolatedZoneLossFence(directory:root,session:old)
        try zoneFence.record()
        defer { try? FileManager.default.removeItem(at:zoneFence.location) }
        XCTAssertThrowsError(try afterRestart.activePointer()) {XCTAssertEqual($0 as? Boundary.IsolatedZoneLossFence.Failure,.held)}
        XCTAssertThrowsError(try afterRestart.finish()) {XCTAssertEqual($0 as? Boundary.IsolatedZoneLossFence.Failure,.held)}
        XCTAssertThrowsError(try afterRestart.replayActive(into:db)) {XCTAssertEqual($0 as? Boundary.IsolatedZoneLossFence.Failure,.held)}
        XCTAssertEqual(afterAdvance.cursor,e)
        XCTAssertEqual(try afterAdvance.outbound(limit:10).saves.map(Boundary.decode),[notYetSent])
        try FileManager.default.removeItem(at:zoneFence.location) // Test-only cleanup for unrelated pointer cases.

        let source=try fresh.journalURL(in:root)
        let marker=root.appendingPathComponent(source.lastPathComponent+".active")
        let markerBytes=try Data(contentsOf:marker)
        let forged=Recovery.Pointer(generation:fresh.generation,stageID:stageID,cursor:e)
        try JSONEncoder().encode(forged).write(to:marker,options:.atomic)
        XCTAssertThrowsError(try afterRestart.activePointer()){XCTAssertEqual($0 as? Recovery.Failure,.invalidPointer)}
        try markerBytes.write(to:marker,options:.atomic)
        // The legacy cursor-only path does not author a verified append.
        try afterAdvance.receive([],from:e,advancingTo:f)
        XCTAssertThrowsError(try afterRestart.activePointer()){XCTAssertEqual($0 as? Gate.Failure,.invalidChain)}
        XCTAssertThrowsError(try Recovery(directory:root,stageID:UUID(),oldJournal:original,gate:sameLease)){
            XCTAssertEqual($0 as? Recovery.Failure,.scope)
        }

        active=wrong
        XCTAssertThrowsError(try restored.replayActive(into:db))
    }

    @MainActor func testBootstrapNeedsCompleteScopedChainAndFeedsBothRealSelectors() throws {
        typealias Gate=Boundary.IsolatedBootstrapGate
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let original=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let newA=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let b=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"B",generation:UUID())
        let deployment=Gate.VersionPolicy(deploymentSchema:2,minimumClient:2,localClient:2,allWritersCompatible:true)
        var active=original,policy=deployment
        let url=try original.journalURL(in:directory)
        let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))
        func gate(_ source:Boundary.Journal,_ session:Boundary.LegacyRoutingPolicy.Session=original)throws->Gate {
            try Gate(journal:source,directory:directory,session:session,policy:deployment,activeSession:{active},activePolicy:{policy})
        }
        let boot=try gate(journal)
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let novel="synthetic-bootstrap",body="太郎が登場。",rule=DialogueDetectionRule.japanese
        let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        try db.write{
            db.add(book)
            RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(body),ruleIdentity:rule.rawValue)
        let personID=UUID(),pendingID=UUID()
        let pending=Boundary.Row(target:.person,id:personID,novelID:novel,name:"太郎",personID:nil,chapter:nil,personProof:.init(page:page,evidence:"太郎が登場"))
        let receipt=try Boundary.encode(.init(id:UUID(),body:.verifiedPhaseReceipt(page:page,mode:.people,proposalIDs:[pendingID])))
        let record=try Boundary.encode(.init(id:pendingID,body:.proposal(pending)))
        let slot=Boundary.SlotProof(page:page,location:0,length:1)
        let deadID=UUID(),oldAssignment=Boundary.Row(target:.assignment,id:deadID,novelID:novel,name:nil,personID:personID,chapter:1,slot:slot)
        let tombstoneClaim=try Boundary.encode(.init(id:UUID(),body:.proposal(oldAssignment)))
        let one=Data([1]),two=Data([2]),three=Data([3]),four=Data([4])
        try boot.receive([receipt],from:nil,to:one,moreComing:true)
        XCTAssertThrowsError(try boot.replayIntoIsolatedRealm(db)){XCTAssertEqual($0 as? Gate.Failure,.partial)}
        XCTAssertThrowsError(try boot.legacySelector(realm:db))
        XCTAssertThrowsError(try boot.receive([record],from:nil,to:two,moreComing:false))
        XCTAssertEqual(journal.cursor,one)
        try boot.receive([],from:one,to:two,moreComing:false)
        XCTAssertThrowsError(try boot.replayIntoIsolatedRealm(db)){XCTAssertEqual($0 as? Gate.Failure,.incompleteGraph)}
        try boot.receive([record,tombstoneClaim],from:two,to:three,moreComing:false)
        let reopened=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))
        let renewed=try gate(reopened)
        XCTAssertTrue(try renewed.replayIntoIsolatedRealm(db).deferred.isEmpty)
        let adapter=try renewed.legacySelector(realm:db)
        XCTAssertEqual(adapter.fullPushCandidates(.person,session:original).first?.1,.typedOnly)
        let missing=CKRecord.ID(recordName:deadID.uuidString,zoneID:RealmManualDialogueAssignment.zoneID)
        XCTAssertEqual(adapter.classify(.inbound,target:.assignment,id:missing,session:original),.typedOnly)
        let invalid=CKRecord(recordType:"invalid",recordID:.init(recordName:UUID().uuidString,zoneID:Boundary.zoneID))
        XCTAssertThrowsError(try renewed.receive([invalid],from:three,to:four,moreComing:true))
        XCTAssertEqual(reopened.cursor,three)
        XCTAssertNotNil(try renewed.legacySelector(realm:db))
        policy = .init(deploymentSchema:2,minimumClient:2,localClient:2,allWritersCompatible:false)
        XCTAssertThrowsError(try renewed.legacySelector(realm:db)){XCTAssertEqual($0 as? Gate.Failure,.version)}
        XCTAssertTrue(adapter.fullPushCandidates(.person,session:original).isEmpty)
        policy=deployment
        active=b
        XCTAssertThrowsError(try gate(reopened,b)){XCTAssertEqual($0 as? Gate.Failure,.scope)}
        active=newA
        XCTAssertThrowsError(try renewed.replayIntoIsolatedRealm(db)){XCTAssertEqual($0 as? Gate.Failure,.wrongLease)}
        XCTAssertThrowsError(try gate(reopened,newA).legacySelector(realm:db)){XCTAssertEqual($0 as? Gate.Failure,.invalidChain)}
        XCTAssertTrue(adapter.fullPushCandidates(.person,session:original).isEmpty)
    }

    @MainActor func testIsolatedLegacyImportRechecksLeaseAndCommitsScopedCursorWithRows() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion,
            objectTypes:[RealmManualDialoguePerson.self,RealmManualDialogueAssignment.self,AIReviewJournalPosition.self]))
        let novel="synthetic-legacy-import"
        let hand=RealmManualDialoguePerson();hand.novelID=novel;hand.name="手動";hand.updatedDate=Date(timeIntervalSince1970:200)
        let typed=RealmManualDialoguePerson();typed.novelID=novel;typed.name="候補";typed.aiReviewState="pending"
        try db.write{db.add([hand,typed])}
        let old=hand.record;old["name"]="古い手動";old["updatedDate"]=Date(timeIntervalSince1970:100)
        let typedInbound=typed.record;typedInbound["name"]="旧同期から上書き"
        let new=RealmManualDialoguePerson();new.novelID=novel;new.name="新規";new.updatedDate=Date(timeIntervalSince1970:100)
        let session=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let newA=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"A",generation:UUID())
        let b=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"B",generation:UUID())
        let tombstone=CKRecord.ID(recordName:UUID().uuidString,zoneID:hand.recordID.zoneID)
        var policy=Boundary.LegacyRoutingPolicy(session:session)
        let claims=Boundary.LegacyRoutingPolicy.Claims(rows:[
            .init(target:.person,id:try XCTUnwrap(UUID(uuidString:typed.id))),
            .init(target:.person,id:try XCTUnwrap(UUID(uuidString:tombstone.recordName)))])
        XCTAssertTrue(policy.update(claims,final:true,session:session))
        var active=session
        typealias Adapter=Boundary.IsolatedLegacyCandidateAdapter
        let source=try Adapter(realm:db,policy:policy,sessionIsCurrent:{active==session})
        let cursor=Data([1])
        XCTAssertThrowsError(try source.importPage(.person,saves:[old,typedInbound,new.record],deletes:[tombstone],from:nil,next:cursor,session:session,beforeCommit:{
            active=b;active=newA
        })){XCTAssertEqual($0 as? Adapter.ImportFailure,.wrongSession)}
        XCTAssertNil(try source.cursor(.person,session:session))
        XCTAssertNil(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:new.id))
        XCTAssertThrowsError(try source.importPage(.person,saves:[],deletes:[],from:nil,next:cursor,session:session))
        policy.begin(newA);XCTAssertTrue(policy.update(claims,final:true,session:newA))
        let fresh=try Adapter(realm:db,policy:policy,sessionIsCurrent:{active==newA})
        let imported=try fresh.importPage(.person,saves:[old,typedInbound,new.record],deletes:[tombstone],from:nil,next:cursor,session:newA)
        XCTAssertEqual(imported.saves,1);XCTAssertEqual(imported.typedSkipped,2);XCTAssertEqual(imported.alreadyCurrent,1)
        XCTAssertEqual(hand.name,"手動");XCTAssertEqual(typed.name,"候補")
        XCTAssertEqual(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:new.id)?.name,"新規")
        XCTAssertEqual(try fresh.cursor(.person,session:newA),cursor)
        XCTAssertNil(try fresh.cursor(.assignment,session:newA))
        XCTAssertNil(try fresh.cursor(.person,session:b))
        XCTAssertThrowsError(try fresh.importPage(.person,saves:[],deletes:[hand.recordID],from:cursor,next:Data([2]),session:newA)){
            XCTAssertEqual($0 as? Adapter.ImportFailure,.deferredManualConflict)
        }
        XCTAssertThrowsError(try fresh.importPage(.person,saves:[],deletes:[],from:nil,next:Data([2]),session:newA)){
            XCTAssertEqual($0 as? Adapter.ImportFailure,.staleCursor)
        }
        XCTAssertEqual(try fresh.cursor(.person,session:newA),cursor)
        XCTAssertFalse(hand.isInvalidated)
    }

    @MainActor func testIsolatedLegacyAdapterFiltersActualIceCreamFullPushAndClassifiesImports() throws {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let typed=RealmManualDialoguePerson(),unindexed=RealmManualDialoguePerson(),hand=RealmManualDialoguePerson()
        let typedAssignment=RealmManualDialogueAssignment(),handNeighbor=RealmManualDialogueAssignment(),unrelated=RealmManualDialogueAssignment()
        let novel="synthetic-legacy-adapter",hash=ManualDialogueDetector.hash("甲。「おはよう」")
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:hash,ruleIdentity:DialogueDetectionRule.japanese.rawValue)
        for person in [typed,unindexed,hand]{person.novelID=novel;person.name="候補"}
        typed.aiReviewState="pending";unindexed.aiReviewState="rejected"
        for assignment in [typedAssignment,handNeighbor,unrelated] {
            assignment.novelID=novel;assignment.chapterNumber=1;assignment.contentHash=hash;assignment.location=2;assignment.length=5
        }
        unrelated.location=22
        typedAssignment.aiReviewState="pending"
        try db.write{db.add([typed,unindexed,hand]);db.add([typedAssignment,handNeighbor,unrelated])}
        let savedTombstone=UUID()
        let session=Boundary.LegacyRoutingPolicy.Session(container:"test",environment:"Development",accountFingerprint:"test",generation:UUID())
        var policy=Boundary.LegacyRoutingPolicy(session:session)
        var live=true
        let notReady=try Boundary.IsolatedLegacyCandidateAdapter(realm:db,policy:policy,sessionIsCurrent:{live})
        XCTAssertTrue(notReady.fullPushCandidates(.person,session:session).isEmpty)
        XCTAssertEqual(notReady.classify(.inbound,target:.person,id:hand.recordID,record:hand.record,session:session),.holdUntilBootstrap)
        let typedID=try XCTUnwrap(UUID(uuidString:typed.id)),typedAssignmentID=try XCTUnwrap(UUID(uuidString:typedAssignment.id))
        XCTAssertTrue(policy.update(.init(rows:[.init(target:.person,id:typedID),.init(target:.assignment,id:typedAssignmentID),.init(target:.assignment,id:savedTombstone)],
                                          slots:[.init(page:page,location:2,length:5)]),final:true,session:session))
        let adapter=try Boundary.IsolatedLegacyCandidateAdapter(realm:db,policy:policy,sessionIsCurrent:{live})
        func decisions(_ target:Boundary.Target)->[String:Boundary.LegacyRoutingPolicy.Decision] {
            Dictionary(uniqueKeysWithValues:adapter.fullPushCandidates(target,session:session).map{($0.0.recordID.recordName,$0.1)})
        }
        XCTAssertEqual(decisions(.person),[typed.id:.typedOnly,unindexed.id:.typedOnly,hand.id:.ordinaryLegacy])
        XCTAssertEqual(decisions(.assignment),[typedAssignment.id:.typedOnly,handNeighbor.id:.preserveHumanAtManagedSlot,unrelated.id:.ordinaryLegacy])
        for direction in [Boundary.LegacyRoutingPolicy.Direction.inbound,.outbound] {
            let missing=CKRecord.ID(recordName:savedTombstone.uuidString,zoneID:typedAssignment.recordID.zoneID)
            XCTAssertEqual(adapter.classify(direction,target:.assignment,id:missing,session:session),.typedOnly)
            XCTAssertEqual(adapter.classify(direction,target:.assignment,id:handNeighbor.recordID,record:handNeighbor.record,session:session),.preserveHumanAtManagedSlot)
            XCTAssertEqual(adapter.classify(direction,target:.assignment,id:unrelated.recordID,record:unrelated.record,session:session),.ordinaryLegacy)
            XCTAssertNil(adapter.classify(direction,target:.person,id:hand.recordID,record:unrelated.record,session:session))
        }
        // A queued candidate from A arrives after account A reopens with a
        // new lease: the old path may no longer dispatch any candidate.
        live=false
        XCTAssertTrue(adapter.fullPushCandidates(.assignment,session:session).isEmpty)
        XCTAssertEqual(adapter.classify(.inbound,target:.person,id:hand.recordID,record:hand.record,session:session),.holdWrongSession)
        XCTAssertFalse(hand.isDeleted);XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,3)
    }

    func testDisabledLegacyRoutingWaitsForCompleteAccountScopedBootstrap() throws {
        typealias Policy=AIReviewCloudBoundary.LegacyRoutingPolicy
        let a=Policy.Session(container:"fake",environment:"Development",accountFingerprint:"A",generation:UUID())
        let b=Policy.Session(container:"fake",environment:"Development",accountFingerprint:"B",generation:UUID())
        let repeatedAccount=Policy.Session(container:"fake",environment:"Development",accountFingerprint:"A",generation:UUID())
        let managed=Policy.RowKey(target:.assignment,id:UUID()),tombstone=Policy.RowKey(target:.person,id:UUID()),hand=Policy.RowKey(target:.assignment,id:UUID())
        let page=Boundary.PageProof(novelID:"n",chapter:1,contentHash:ManualDialogueDetector.hash("「合成」"),ruleIdentity:"japanese")
        let slot=Boundary.SlotProof(page:page,location:0,length:4)
        var router=Policy(session:a)
        XCTAssertEqual(router.route(.outbound,change:.save,row:managed,session:a),.holdUntilBootstrap)
        XCTAssertTrue(router.update(.init(rows:[managed],slots:[slot]),final:false,session:a))
        XCTAssertEqual(router.route(.inbound,change:.delete,row:managed,session:a),.holdUntilBootstrap)
        XCTAssertTrue(router.update(.init(rows:[tombstone],slots:[]),final:true,session:a))
        for direction in [Policy.Direction.inbound,.outbound] {
            XCTAssertEqual(router.route(direction,change:.save,row:managed,slot:slot,session:a),.typedOnly)
            XCTAssertEqual(router.route(direction,change:.delete,row:tombstone,session:a),.typedOnly)
            XCTAssertEqual(router.route(direction,change:.save,row:hand,slot:slot,session:a),.preserveHumanAtManagedSlot)
            XCTAssertEqual(router.route(direction,change:.save,row:hand,session:a),.ordinaryLegacy)
        }
        // Duplicate incremental page does not remove an earlier reservation
        // or a tombstone. Starting a different session must clear both.
        XCTAssertTrue(router.update(.init(rows:[managed],slots:[slot]),final:false,session:a))
        XCTAssertEqual(router.route(.inbound,change:.delete,row:tombstone,session:a),.typedOnly)
        router.begin(b)
        XCTAssertFalse(router.update(.init(rows:[managed],slots:[slot]),final:true,session:a))
        XCTAssertEqual(router.route(.inbound,change:.save,row:hand,session:a),.holdWrongSession)
        XCTAssertEqual(router.route(.inbound,change:.save,row:hand,session:b),.holdUntilBootstrap)
        XCTAssertTrue(router.update(.init(),final:true,session:b))
        XCTAssertEqual(router.route(.inbound,change:.delete,row:managed,session:b),.ordinaryLegacy)
        router.begin(repeatedAccount)
        XCTAssertFalse(router.update(.init(),final:true,session:a))
        XCTAssertEqual(router.route(.outbound,change:.save,row:hand,session:repeatedAccount),.holdUntilBootstrap)
    }

    @MainActor func testIsolatedTypedDialogueDeclineRoundTripsWithoutVetoOrPersonMutation() throws {
        let novel="synthetic-dialogue-decline",text="甲。「一」 乙。「二」",rule=DialogueDetectionRule.japanese
        let quotes=ManualDialogueDetector.candidates(text,rule:rule)
        XCTAssertEqual(quotes.count,2)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let range=quotes[0].range
        let receiptKey=AIAnalysisRealmStore.pendingPhaseID(novelID:novel,chapter:1,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
        do {
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel(),original=RealmManualDialoguePerson(),manual=RealmManualDialoguePerson()
            book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            original.novelID=novel;original.name="甲";manual.novelID=novel;manual.name="乙"
            let other=RealmManualDialogueAssignment()
            other.novelID=novel;other.chapterNumber=1;other.contentHash=page.contentHash
            other.location=quotes[1].range.location;other.length=quotes[1].range.length;other.kind="person"
            other.personID=manual.id;other.aiReviewState="pending";other.aiReviewOrigin=UUID().uuidString
            try db.write{
                db.add(book);db.add([original,manual]);db.add(other)
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            let rowID=UUID(),proposalID=UUID(),receiptID=UUID(),personID=try XCTUnwrap(UUID(uuidString:original.id))
            let packet=Boundary.Row(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:1,
                                    slot:.init(page:page,location:range.location,length:range.length))
            var reducer=Boundary.Reducer()
            let proposal=try Boundary.encode(Operation(id:proposalID,body:.proposal(packet)))
            try reducer.ingest(Boundary.encode(Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID]))))
            try reducer.ingest(proposal)
            XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
            let row=try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString))
            let receipt=try XCTUnwrap(db.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey))
            let session=Boundary.LegacyRoutingPolicy.Session(container:"fixture",environment:"Development",accountFingerprint:"synthetic",generation:UUID())
            let slot=try XCTUnwrap(packet.slot)
            let decline=Operation(id:UUID(),body:.rejectVerifiedDialogue(proposalID:proposalID,receiptID:receiptID,slot:slot))
            func reject(_ event:Operation)throws {
                try Boundary.IsolatedOutboundIntent.rejectImportedDialogue(event,known:reducer,realm:db,captured:session,active:session)
            }
            let wrongReceipt=Operation(id:UUID(),body:.rejectVerifiedDialogue(proposalID:proposalID,receiptID:UUID(),slot:slot))
            XCTAssertThrowsError(try db.write{try reject(wrongReceipt)})
            var forged=Boundary.Reducer()
            try forged.ingest(proposal)
            try forged.ingest(Boundary.encode(wrongReceipt))
            XCTAssertEqual(forged.projection(of:proposalID)?.disposition,.pending)
            enum Aborted:Error {case transaction}
            XCTAssertThrowsError(try db.write{try reject(decline);throw Aborted.transaction})
            XCTAssertEqual(row.aiReviewState,"pending")
            XCTAssertTrue(db.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
            try db.write{try reject(decline)}
            try db.write{try reject(decline)}
            XCTAssertEqual(row.aiReviewState,"rejected")
            XCTAssertEqual(receipt.disposition,"pending")
            XCTAssertEqual(other.aiReviewState,"pending")
            XCTAssertEqual(original.aiReviewState,"")
            XCTAssertFalse(original.isDeleted)
            XCTAssertTrue(db.objects(RealmManualDialogueAutoGuard.self).isEmpty)
            XCTAssertEqual(db.objects(RealmManualDialogueAIOutboundIntent.self).count,1)
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            defer{try? FileManager.default.removeItem(at:directory)}
            let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:session.journalURL(in:directory))))
            XCTAssertEqual(try Boundary.IsolatedOutboundIntent.transfer(app:db,journal:journal,directory:directory,captured:session,active:{session}),1)
            let wire=try XCTUnwrap(journal.outbound(limit:2).saves.first)
            XCTAssertEqual(try Boundary.decode(wire),decline)
            let phase=try Boundary.encode(Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID])))
            let confirm=try Boundary.encode(Operation(id:UUID(),body:.confirm(proposalID:proposalID,edited:packet)))
            // The receiver first displays this same imported proposal. Deliver
            // its decline and a concurrent confirmation in both orders.
            for ordered in [[wire,confirm],[confirm,wire]] {
                let remote=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
                try remote.write{
                    let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
                    let person=RealmManualDialoguePerson();person.id=original.id;person.novelID=novel;person.name="甲"
                    remote.add(book);remote.add(person)
                    RealmStoryBulk.SetStoryWith(realm:remote,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
                }
                let inbox=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:directory.appendingPathComponent(UUID().uuidString+".realm"))))
                let one=Data([1]),two=Data([2]),three=Data([3])
                try inbox.receive([phase,proposal],from:nil,advancingTo:one)
                _ = try inbox.rebuild().replayIntoIsolatedRealm(remote)
                let received=try XCTUnwrap(remote.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString))
                XCTAssertEqual(received.aiReviewState,"pending")
                try inbox.receive([ordered[0]],from:one,advancingTo:two)
                XCTAssertTrue(try inbox.rebuild().replayIntoIsolatedRealm(remote).deferred.isEmpty)
                XCTAssertEqual(received.aiReviewState,ordered[0].recordID==wire.recordID ? "rejected":"")
                try inbox.receive([ordered[1],wire],from:two,advancingTo:three)
                XCTAssertTrue(try inbox.rebuild().replayIntoIsolatedRealm(remote).deferred.isEmpty)
                XCTAssertEqual(received.aiReviewState,"")
                XCTAssertEqual(received.personID,original.id)
                XCTAssertTrue(remote.objects(RealmManualDialogueAutoGuard.self).isEmpty)
                // A later independent non-AI assignment and repeat delivery
                // must never be changed by the previous proposal's decline.
                let hand=RealmManualDialoguePerson()
                try remote.write{hand.novelID=novel;hand.name="乙";remote.add(hand);received.personID=hand.id}
                XCTAssertTrue(try inbox.rebuild().replayIntoIsolatedRealm(remote).deferred.isEmpty)
                XCTAssertEqual(received.personID,hand.id)
            }
        }
    }

    @MainActor func testIsolatedImportedDialogueConfirmationStagesExactlyOnce() throws {
        let novel="synthetic-local-settle",text="甲。「一」 乙。「二」",rule=DialogueDetectionRule.japanese
        let quotes=ManualDialogueDetector.candidates(text,rule:rule)
        XCTAssertEqual(quotes.count,2)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let range=quotes[0].range
        let receiptKey=AIAnalysisRealmStore.pendingPhaseID(novelID:novel,chapter:1,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
        do {
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel(),original=RealmManualDialoguePerson(),manual=RealmManualDialoguePerson()
            book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            original.novelID=novel;original.name="甲";manual.novelID=novel;manual.name="乙"
            let other=RealmManualDialogueAssignment()
            other.novelID=novel;other.chapterNumber=1;other.contentHash=page.contentHash
            other.location=quotes[1].range.location;other.length=quotes[1].range.length;other.kind="person"
            other.personID=manual.id;other.aiReviewState="pending";other.aiReviewOrigin=UUID().uuidString
            try db.write{
                db.add(book);db.add([original,manual]);db.add(other)
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            let rowID=UUID(),proposalID=UUID(),receiptID=UUID(),personID=try XCTUnwrap(UUID(uuidString:original.id))
            let packet=Boundary.Row(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:1,
                                    slot:.init(page:page,location:range.location,length:range.length))
            var reducer=Boundary.Reducer()
            let proposal=try Boundary.encode(Operation(id:proposalID,body:.proposal(packet)))
            try reducer.ingest(Boundary.encode(Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID]))))
            try reducer.ingest(proposal)
            XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
            let row=try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString))
            let receipt=try XCTUnwrap(db.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey))
            let session=Boundary.LegacyRoutingPolicy.Session(container:"fixture",environment:"Development",accountFingerprint:"synthetic",generation:UUID())
            let operation=Operation(id:UUID(),body:.confirm(proposalID:proposalID,edited:packet))
            func confirm(_ event:Operation,receiptID:UUID)throws {
                try Boundary.IsolatedOutboundIntent.confirmImportedDialogue(event,receiptID:receiptID,known:reducer,realm:db,captured:session,active:session)
            }
            XCTAssertThrowsError(try db.write{try confirm(operation,receiptID:UUID())})
            let oldOrigin=row.aiReviewOrigin
            try db.write{row.aiReviewOrigin=UUID().uuidString}
            XCTAssertThrowsError(try db.write{try confirm(operation,receiptID:receiptID)})
            try db.write{row.aiReviewOrigin=oldOrigin;original.aiReviewState="pending"}
            XCTAssertThrowsError(try db.write{try confirm(operation,receiptID:receiptID)})
            try db.write{original.aiReviewState=""}
            enum Aborted:Error {case transaction}
            XCTAssertThrowsError(try db.write{try confirm(operation,receiptID:receiptID);throw Aborted.transaction})
            XCTAssertEqual(row.aiReviewState,"pending")
            XCTAssertTrue(db.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
            try db.write{try confirm(operation,receiptID:receiptID)}
            XCTAssertEqual(row.aiReviewState,"")
            XCTAssertEqual(receipt.disposition,"pending")
            XCTAssertEqual(other.aiReviewState,"pending")
            try db.write{row.personID=manual.id}
            try db.write{try confirm(operation,receiptID:receiptID)}
            XCTAssertThrowsError(try db.write{try confirm(Operation(id:UUID(),body:operation.body),receiptID:receiptID)})
            XCTAssertEqual(row.personID,manual.id)
            XCTAssertEqual(db.objects(RealmManualDialogueAIOutboundIntent.self).count,1)
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            defer{try? FileManager.default.removeItem(at:directory)}
            let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:session.journalURL(in:directory))))
            XCTAssertEqual(try Boundary.IsolatedOutboundIntent.transfer(app:db,journal:journal,directory:directory,captured:session,active:{session}),1)
            XCTAssertEqual(try Boundary.IsolatedOutboundIntent.transfer(app:db,journal:journal,directory:directory,captured:session,active:{session}),0)
            try reducer.ingest(Boundary.encode(operation))
            XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
            XCTAssertEqual(row.personID,manual.id)
            XCTAssertEqual(other.aiReviewState,"pending")
        }
    }

    @MainActor func testImportedReceiptCanSettleLocallyWithoutReplayingOverHandData() throws {
        let novel="synthetic-local-settle",text="甲。「一」 乙。「二」",rule=DialogueDetectionRule.japanese
        let quotes=ManualDialogueDetector.candidates(text,rule:rule)
        XCTAssertEqual(quotes.count,2)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let range=quotes[0].range
        let receiptKey=AIAnalysisRealmStore.pendingPhaseID(novelID:novel,chapter:1,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
        for accepted in [false,true] {
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel(),original=RealmManualDialoguePerson(),manual=RealmManualDialoguePerson()
            book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            original.novelID=novel;original.name="甲";manual.novelID=novel;manual.name="乙"
            let other=RealmManualDialogueAssignment()
            other.novelID=novel;other.chapterNumber=1;other.contentHash=page.contentHash
            other.location=quotes[1].range.location;other.length=quotes[1].range.length;other.kind="person"
            other.personID=manual.id;other.aiReviewState="pending";other.aiReviewOrigin=UUID().uuidString
            try db.write{
                db.add(book);db.add([original,manual]);db.add(other)
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            let rowID=UUID(),proposalID=UUID(),receiptID=UUID(),personID=try XCTUnwrap(UUID(uuidString:original.id))
            let packet=Boundary.Row(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:1,
                                    slot:.init(page:page,location:range.location,length:range.length))
            var reducer=Boundary.Reducer()
            let proposal=try Boundary.encode(Operation(id:proposalID,body:.proposal(packet)))
            try reducer.ingest(Boundary.encode(Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID]))))
            try reducer.ingest(proposal)
            XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
            let row=try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString))
            let receipt=try XCTUnwrap(db.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey))
            XCTAssertEqual(try JSONDecoder().decode([String:String].self,from:Data(receipt.projectedAssignmentOwnersJSON.utf8)),[row.id:proposalID.uuidString])
            // A stale membership list alone is not authority to act on another proposal.
            try db.write {
                receipt.assignmentIDsJSON=String(decoding:try JSONEncoder().encode([row.id,other.id]),as:UTF8.self)
                try AIAnalysisRealmStore.settleLocalPending(realm:db,novelID:novel,chapters:[1],accept:accepted)
            }
            XCTAssertEqual(row.aiReviewState,accepted ? "":"rejected")
            XCTAssertEqual(other.aiReviewState,"pending")
            if accepted {try db.write{row.personID=manual.id}}
            try reducer.ingest(proposal)
            for _ in 0..<2 {XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)}
            XCTAssertEqual(receipt.disposition,accepted ? "confirmed":"rejected")
            XCTAssertEqual(row.aiReviewState,accepted ? "":"rejected")
            XCTAssertEqual(row.personID,accepted ? manual.id:original.id)
            XCTAssertEqual(other.personID,manual.id);XCTAssertEqual(other.aiReviewState,"pending")
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,2)
        }
    }

    @MainActor func testCompetingExactPhaseReceiptsHoldBothSnapshotsAndLeaveOtherPhasesAlone() throws {
        let novel="synthetic-competing-phase",body="太郎が登場。「はい」",second="第二話。"
        let rule=DialogueDetectionRule.japanese
        func proof(_ chapter:Int,_ text:String)->Boundary.PageProof {
            .init(novelID:novel,chapter:chapter,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        }
        let page=proof(1,body),next=proof(2,second)
        let personID=UUID(),proposalID=UUID(),nonemptyID=UUID(),emptyID=UUID(),dialogueID=UUID(),nextID=UUID()
        let person=Boundary.Row(target:.person,id:personID,novelID:novel,name:"太郎",personID:nil,chapter:nil,personProof:.init(page:page,evidence:"太郎が登場"))
        let proposal=try Boundary.encode(.init(id:proposalID,body:.proposal(person)))
        let nonempty=try Boundary.encode(.init(id:nonemptyID,body:.verifiedPhaseReceipt(page:page,mode:.people,proposalIDs:[proposalID])))
        let empty=try Boundary.encode(.init(id:emptyID,body:.verifiedPhaseReceipt(page:page,mode:.people,proposalIDs:[])))
        let dialogue=try Boundary.encode(.init(id:dialogueID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[])))
        let nextReceipt=try Boundary.encode(.init(id:nextID,body:.verifiedPhaseReceipt(page:next,mode:.people,proposalIDs:[])))
        func fixture()throws->Realm {
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            try db.write{
                db.add(book)
                for (chapter,text) in [(1,body),(2,second)] {
                    RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
                }
            }
            return db
        }
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let url=directory.appendingPathComponent("journal.realm")
        let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))
        let one=Data([1]),two=Data([2])
        try journal.receive([proposal,nonempty],from:nil,advancingTo:one)
        let first=try fixture(),initial=try journal.rebuild()
        XCTAssertTrue(try initial.replayIntoIsolatedRealm(first).deferred.isEmpty)
        let original=try XCTUnwrap(first.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID.uuidString))
        try first.write{original.name="手動改名";original.aiReviewState=""}
        try journal.receive([empty,dialogue,nextReceipt,nonempty],from:one,advancingTo:two)
        let reopened=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:url)))
        let rebuilt=try reopened.rebuild(),fresh=try fixture()
        for (index,db) in [first,fresh].enumerated() {
            let report=try rebuilt.replayIntoIsolatedRealm(db)
            XCTAssertEqual(report.checkedReceipts,2)
            XCTAssertEqual(report.receiptConflicts.count,1)
            XCTAssertEqual(report.receiptConflicts.first?.page,page)
            XCTAssertEqual(report.receiptConflicts.first?.phase,.people)
            XCTAssertEqual(Set(report.receiptConflicts.first?.receiptIDs ?? []),[nonemptyID,emptyID])
            XCTAssertEqual(Set(report.deferred.map(\.itemID)),[nonemptyID,emptyID])
            XCTAssertTrue(report.deferred.allSatisfy{$0.reason == .competingReceipts})
            XCTAssertEqual(Set(db.objects(RealmManualDialogueAIPhaseReceipt.self).map(\.runID)),
                           index == 0 ? [nonemptyID.uuidString,dialogueID.uuidString,nextID.uuidString] : [dialogueID.uuidString,nextID.uuidString])
            XCTAssertThrowsError(try db.write{try rebuilt.applyVerifiedPeople(nonemptyID,realm:db)}) {
                XCTAssertEqual($0 as? Boundary.ProjectionFailure,.competingReceipts)
            }
        }
        XCTAssertEqual(original.name,"手動改名");XCTAssertEqual(original.aiReviewState,"")
        XCTAssertNil(fresh.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID.uuidString))
        XCTAssertEqual(reopened.cursor,two)
    }

    @MainActor func testIsolatedImportedPersonConfirmationPreservesLocalDisplayAndReplays() throws {
        let novel="synthetic-person-confirm",body="太郎が登場。次郎が登場。"
        let rule=DialogueDetectionRule.japanese
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(body),ruleIdentity:rule.rawValue)
        let personID=UUID(),otherID=UUID(),proposalID=UUID(),otherProposal=UUID(),receiptID=UUID()
        let person=Boundary.Row(target:.person,id:personID,novelID:novel,name:"太郎",personID:nil,chapter:nil,personProof:.init(page:page,evidence:"太郎が登場"))
        let other=Boundary.Row(target:.person,id:otherID,novelID:novel,name:"次郎",personID:nil,chapter:nil,personProof:.init(page:page,evidence:"次郎が登場"))
        let inbound=try [
            Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.people,proposalIDs:[proposalID,otherProposal])),
            Operation(id:proposalID,body:.proposal(person)),Operation(id:otherProposal,body:.proposal(other))
        ].map(Boundary.encode)
        var known=Boundary.Reducer()
        for record in inbound{try known.ingest(record)}
        func fixture()throws->Realm {
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            try db.write{
                db.add(book)
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            return db
        }
        let db=try fixture()
        XCTAssertTrue(try known.replayIntoIsolatedRealm(db).deferred.isEmpty)
        let row=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID.uuidString))
        let sibling=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:otherID.uuidString))
        let session=Boundary.LegacyRoutingPolicy.Session(container:"fixture",environment:"Development",accountFingerprint:"synthetic",generation:UUID())
        let event=Operation(id:UUID(),body:.confirm(proposalID:proposalID,edited:person))
        func confirm(_ id:UUID=receiptID)throws {
            try Boundary.IsolatedOutboundIntent.confirmImportedPerson(event,receiptID:id,known:known,realm:db,captured:session,active:session)
        }
        XCTAssertThrowsError(try db.write{try confirm(UUID())})
        try db.write{row.aiReviewOrigin=otherProposal.uuidString}
        XCTAssertThrowsError(try db.write{try confirm()})
        let aliases=String(decoding:try JSONEncoder().encode(["タロ"]),as:UTF8.self)
        try db.write{row.aiReviewOrigin=proposalID.uuidString;row.aliasesJSON=aliases;row.speakerID="local-voice";row.avatarStyleJSON="local-avatar"}
        enum Rollback:Error {case interruption}
        XCTAssertThrowsError(try db.write{try confirm();throw Rollback.interruption})
        XCTAssertTrue(db.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        XCTAssertEqual(row.aiReviewState,"pending")
        try db.write{try confirm()}
        XCTAssertEqual(row.aiReviewState,"")
        XCTAssertEqual(sibling.aiReviewState,"pending")
        XCTAssertEqual(row.aliasesJSON,aliases);XCTAssertEqual(row.speakerID,"local-voice");XCTAssertEqual(row.avatarStyleJSON,"local-avatar")
        try db.write{row.name="手動の名前";try confirm()}
        XCTAssertEqual(db.objects(RealmManualDialogueAIOutboundIntent.self).count,1)
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let journal=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:session.journalURL(in:directory))))
        XCTAssertEqual(try Boundary.IsolatedOutboundIntent.transfer(app:db,journal:journal,directory:directory,captured:session,active:{session}),1)
        let wire=try XCTUnwrap(journal.outbound(limit:2).saves.first)
        XCTAssertEqual(try Boundary.decode(wire),event)
        let remote=try fixture()
        let inbox=Boundary.Journal(realm:try Realm(configuration:Boundary.Journal.configuration(fileURL:directory.appendingPathComponent("remote.realm"))))
        try inbox.receive([wire]+inbound,from:nil,advancingTo:Data([1]))
        let replay=try inbox.rebuild()
        XCTAssertTrue(try replay.replayIntoIsolatedRealm(remote).deferred.isEmpty)
        let received=try XCTUnwrap(remote.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID.uuidString))
        XCTAssertEqual(received.aiReviewState,"");XCTAssertEqual(received.name,"太郎")
        XCTAssertTrue(try replay.replayIntoIsolatedRealm(db).deferred.isEmpty)
        XCTAssertEqual(row.name,"手動の名前");XCTAssertEqual(row.aliasesJSON,aliases);XCTAssertEqual(row.speakerID,"local-voice");XCTAssertEqual(row.avatarStyleJSON,"local-avatar")
    }

    @MainActor func testOfflineVerifiedPersonHonorsOriginalEvidenceAndDoesNotJoinHandCreatedPerson() throws {
        let novel="synthetic-person-proof",body="😀太郎が登場。「どうも」",other="場面だけ描写。"
        let rule=DialogueDetectionRule.japanese
        func proof(_ chapter:Int,_ text:String)->Boundary.PageProof {
            .init(novelID:novel,chapter:chapter,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        }
        let one=proof(1,body),two=proof(2,other),personID=UUID(),personProposal=UUID(),personReceipt=UUID()
        let evidence="太郎が登場"
        let person=Boundary.Row(target:.person,id:personID,novelID:novel,name:"太郎",personID:nil,chapter:nil,personProof:.init(page:one,evidence:evidence))
        let receipt=Operation(id:personReceipt,body:.verifiedPhaseReceipt(page:one,mode:.people,proposalIDs:[personProposal]))
        let proposal=Operation(id:personProposal,body:.proposal(person))
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let book=RealmNovel();book.novelID=novel;book.dialogueDetectionRuleRaw=rule.rawValue;book.type = .UserCreated
        let hand=RealmManualDialoguePerson();hand.novelID=novel;hand.name="太郎";hand.speakerID="user-voice"
        try db.write{
            db.add(book);db.add(hand)
            for (chapter,text) in [(1,body),(2,other)] {
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:chapter,downloadDate:Date()))
            }
        }
        var stale=Boundary.Reducer()
        var invalid=person;invalid.personProof = .init(page:one,evidence:"太郎がいない")
        try stale.ingest(Boundary.encode(receipt));try stale.ingest(Boundary.encode(.init(id:personProposal,body:.proposal(invalid))))
        XCTAssertThrowsError(try db.write{try stale.applyVerifiedPeople(personReceipt,realm:db)}){XCTAssertEqual($0 as? Boundary.ProjectionFailure,.stalePage)}
        XCTAssertTrue(db.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let quote=try XCTUnwrap(ManualDialogueDetector.candidates(body,rule:rule).first)
        let assignmentID=UUID(),assignmentProposal=UUID(),dialogueReceipt=UUID()
        let assignment=Boundary.Row(target:.assignment,id:assignmentID,novelID:novel,name:nil,personID:personID,chapter:1,slot:.init(page:one,location:quote.range.location,length:quote.range.length))
        var reducer=Boundary.Reducer()
        try reducer.ingest(Boundary.encode(receipt))
        try reducer.ingest(Boundary.encode(.init(id:assignmentProposal,body:.proposal(assignment))))
        try reducer.ingest(Boundary.encode(.init(id:dialogueReceipt,body:.verifiedPhaseReceipt(page:one,mode:.dialogue,proposalIDs:[assignmentProposal]))))
        try reducer.ingest(Boundary.encode(.init(id:UUID(),body:.verifiedPhaseReceipt(page:two,mode:.people,proposalIDs:[]))))
        let waiting=try reducer.replayIntoIsolatedRealm(db)
        XCTAssertEqual(waiting.checkedReceipts,1);XCTAssertEqual(waiting.deferred.map(\.reason),[.incomplete,.incomplete])
        let personRecord=try Boundary.encode(proposal)
        XCTAssertEqual(personRecord["schemaVersion"] as? NSNumber,2)
        try reducer.ingest(personRecord)
        let collision=try reducer.replayIntoIsolatedRealm(db)
        XCTAssertTrue(collision.deferred.contains(.init(itemID:personReceipt,reason:.unresolvedConflict)))
        XCTAssertEqual(hand.name,"太郎");XCTAssertEqual(hand.speakerID,"user-voice")
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
        try db.write{hand.name="別人"}
        for _ in 0..<2 {
            XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
            XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,2)
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
            XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count,3)
        }
        let projected=try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID.uuidString))
        XCTAssertEqual(projected.name,"太郎");XCTAssertEqual(projected.speakerID,"")
        XCTAssertEqual(Boundary.Operation(id:personProposal,body:.proposal(person)),try Boundary.decode(personRecord))
        XCTAssertTrue(AIAnalysisRealmStore.localEvidence(realm:db,novelID:novel).contains{$0.chapter==1 && $0.detection.evidence==evidence})
        try db.write{projected.name="自分で編集";projected.speakerID="user-voice";projected.aiReviewState=""}
        XCTAssertTrue(try reducer.replayIntoIsolatedRealm(db).deferred.isEmpty)
        XCTAssertEqual(projected.name,"自分で編集");XCTAssertEqual(projected.speakerID,"user-voice")
    }

    @MainActor func testDurableCursorDoesNotHideUnappliedProofAfterRestart() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:dir)}
        let config=Boundary.Journal.configuration(fileURL:dir.appendingPathComponent("review.realm"))
        let novel="synthetic-recovery",text="😀甲。「保留」 乙。「解除」",rule=DialogueDetectionRule.japanese
        let picks=ManualDialogueDetector.candidates(text,rule:rule)
        XCTAssertEqual(picks.count,2)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        func slot(_ index:Int)->Boundary.SlotProof{.init(page:page,location:picks[index].range.location,length:picks[index].range.length)}
        let personID=UUID(),rowID=UUID(),proposalID=UUID(),receiptID=UUID(),clearID=UUID()
        let records=try [
            Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID])),
            Operation(id:clearID,body:.humanClear(slot:slot(1))),
            Operation(id:proposalID,body:.proposal(.init(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:1,slot:slot(0))))
        ].map(Boundary.encode)
        let cursor=Data([77])
        // Simulates termination after transport commit, before any app write.
        try autoreleasepool {
            let inbox=Boundary.Journal(realm:try Realm(configuration:config))
            try inbox.receive(records,from:nil,advancingTo:cursor)
            try inbox.enqueue([Operation(id:UUID(),body:.humanClear(slot:slot(0)))])
        }
        let app=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        func replay()throws->Boundary.ReplayReport {
            try autoreleasepool {
                let reopened=Boundary.Journal(realm:try Realm(configuration:config))
                let report=try reopened.replayIntoIsolatedRealm(app)
                XCTAssertEqual(reopened.cursor,cursor)
                XCTAssertEqual(try reopened.outbound(limit:10).saves.count,1)
                return report
            }
        }
        XCTAssertEqual(try replay().deferred.map(\.reason),[.missingPage,.missingPage])
        XCTAssertTrue(app.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        try app.write{
            app.add(book)
            RealmStoryBulk.SetStoryWith(realm:app,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
        }
        let waiting=try replay()
        XCTAssertEqual(waiting.checkedClearPages,1)
        XCTAssertEqual(waiting.deferred,[.init(itemID:receiptID,reason:.incomplete)])
        XCTAssertEqual(app.objects(RealmManualDialogueAutoGuard.self).count,1,"Independent human clear is not hidden by a missing person")
        XCTAssertTrue(app.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertTrue(app.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let person=RealmManualDialoguePerson();person.id=personID.uuidString;person.novelID=novel;person.name="甲"
        try app.write{app.add(person)}
        for _ in 0..<3 {
            let report=try replay()
            XCTAssertTrue(report.deferred.isEmpty);XCTAssertEqual(report.checkedReceipts,1)
            XCTAssertEqual(app.objects(RealmManualDialogueAssignment.self).count,1)
            XCTAssertEqual(app.objects(RealmManualDialogueAIPhaseReceipt.self).count,1)
            XCTAssertEqual(app.objects(RealmManualDialogueAutoGuard.self).count,1)
        }
    }

    @MainActor func testOfflineHumanClearConvergesForOppositeArrivalOrdersAndProtectsHandRows() throws {
        typealias Cloud=AIReviewCloudBoundary
        let novel="synthetic-human-clear",text="😀太郎。「同じ」 次郎。「手動」"
        let rule=DialogueDetectionRule.japanese
        let ranges=ManualDialogueDetector.candidates(text,rule:rule).map(\.range)
        XCTAssertEqual(ranges.count,2)
        let page=Cloud.PageProof(novelID:novel,chapter:1,contentHash:ManualDialogueDetector.hash(text),ruleIdentity:rule.rawValue)
        let slot=Cloud.SlotProof(page:page,location:ranges[0].location,length:ranges[0].length)
        let personID=UUID(),rowID=UUID(),proposalID=UUID(),receiptID=UUID()
        let proposal=try Cloud.encode(.init(id:proposalID,body:.proposal(.init(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:1,slot:slot))))
        let receipt=try Cloud.encode(.init(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID])))
        let clear=try Cloud.encode(.init(id:UUID(),body:.humanClear(slot:slot)))
        let wrongRange=try Cloud.encode(.init(id:UUID(),body:.humanClear(slot:.init(page:page,location:slot.location+1,length:slot.length))))
        XCTAssertEqual(clear["schemaVersion"] as? NSNumber,2)
        let guardID=AIAnalysisRealmStore.autoGuardID(novelID:novel,chapter:1,hash:page.contentHash,range:ranges[0])
        let receiptKey=AIAnalysisRealmStore.pendingPhaseID(novelID:novel,chapter:1,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
        for clearFirst in [true,false] {
            var reducer=Cloud.Reducer()
            let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
            let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
            let person=RealmManualDialoguePerson();person.id=personID.uuidString;person.novelID=novel;person.name="太郎"
            let manual=RealmManualDialogueAssignment();manual.novelID=novel;manual.chapterNumber=1;manual.contentHash=page.contentHash
            manual.location=ranges[1].location;manual.length=ranges[1].length;manual.kind="normal"
            try db.write{
                db.add(book);db.add(person);db.add(manual)
                RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:1,downloadDate:Date()))
            }
            var invalid=Cloud.Reducer();try invalid.ingest(wrongRange)
            XCTAssertThrowsError(try db.write{try invalid.applyVerifiedHumanClears(page,realm:db)}){XCTAssertEqual($0 as? Cloud.ProjectionFailure,.stalePage)}
            XCTAssertTrue(db.objects(RealmManualDialogueAutoGuard.self).isEmpty)
            if clearFirst {
                try reducer.ingest(clear)
                try db.write{try reducer.applyVerifiedHumanClears(page,realm:db)}
                try reducer.ingest(receipt);try reducer.ingest(proposal)
            } else {
                try reducer.ingest(proposal);try reducer.ingest(receipt)
                try db.write{try reducer.applyVerifiedDialogue(receiptID,realm:db)}
                XCTAssertEqual(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString)?.aiReviewState,"pending")
                try reducer.ingest(clear)
                try db.write{try reducer.applyVerifiedHumanClears(page,realm:db)}
                XCTAssertEqual(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString)?.aiReviewState,"rejected")
                XCTAssertEqual(db.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey)?.assignmentIDsJSON,"[]")
            }
            try reducer.ingest(proposal);try reducer.ingest(clear)
            try db.write{try reducer.applyVerifiedDialogue(receiptID,realm:db)}
            XCTAssertNotNil(db.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:guardID))
            let active=db.objects(RealmManualDialogueAssignment.self).filter("aiReviewState != %@", "rejected")
            XCTAssertEqual(active.map(\.id),[manual.id])
            let completed=try XCTUnwrap(db.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey))
            XCTAssertEqual(completed.disposition,"pending");XCTAssertEqual(completed.assignmentIDsJSON,"[]");XCTAssertEqual(completed.personIDsJSON,"[]")
            // A real human set directly on the cleared slot is still protected.
            let hand=RealmManualDialogueAssignment();hand.novelID=novel;hand.chapterNumber=1;hand.contentHash=page.contentHash
            hand.location=slot.location;hand.length=slot.length;hand.kind="normal"
            try db.write{db.add(hand);try reducer.applyVerifiedHumanClears(page,realm:db);try reducer.applyVerifiedDialogue(receiptID,realm:db)}
            XCTAssertEqual(hand.kind,"normal");XCTAssertTrue(hand.aiReviewState.isEmpty)
        }
    }

    @MainActor func testOfflineVerifiedDialogueRefusesStaleSameQuoteAndProtectsManualReplay() throws {
        typealias Cloud=AIReviewCloudBoundary
        let novel="synthetic-projection",match="太郎は言った。「おはよう」",renumbered="次郎は言った。「おはよう」"
        let rule=DialogueDetectionRule.japanese
        let range=try XCTUnwrap(ManualDialogueDetector.candidates(match,rule:rule).first?.range)
        let secondRange=try XCTUnwrap(ManualDialogueDetector.candidates(renumbered,rule:rule).first?.range)
        XCTAssertEqual(range,secondRange)
        XCTAssertEqual((match as NSString).substring(with:range),(renumbered as NSString).substring(with:secondRange))
        let personID=UUID(),rowID=UUID(),proposalID=UUID(),receiptID=UUID()
        let page=Cloud.PageProof(novelID:novel,chapter:2,contentHash:ManualDialogueDetector.hash(match),ruleIdentity:rule.rawValue)
        let row=Cloud.Row(target:.assignment,id:rowID,novelID:novel,name:nil,personID:personID,chapter:2,slot:.init(page:page,location:range.location,length:range.length))
        let proposal=Cloud.Operation(id:proposalID,body:.proposal(row))
        let receipt=Cloud.Operation(id:receiptID,body:.verifiedPhaseReceipt(page:page,mode:.dialogue,proposalIDs:[proposalID]))
        var reducer=Cloud.Reducer()
        let encoded=try Cloud.encode(proposal);XCTAssertEqual(encoded["schemaVersion"] as? NSNumber,2)
        try reducer.ingest(Cloud.encode(receipt))
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        let book=RealmNovel();book.novelID=novel;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        let person=RealmManualDialoguePerson();person.id=personID.uuidString;person.novelID=novel;person.name="太郎"
        func store(_ body:String,_ chapter:Int){RealmStoryBulk.SetStoryWith(realm:db,story:.init(url:"",subtitle:"",content:body,novelID:novel,chapterNumber:chapter,downloadDate:Date()))}
        try db.write{db.add(book);db.add(person);store("前の章",1);store(match,2);store(renumbered,3)}
        let bulk=try XCTUnwrap(RealmStoryBulk.SearchStoryBulkWith(realm:db,novelID:novel,chapterNumber:2))
        func replacePersistedPageTwo(_ body:String)throws {
            let pages=[(1,"前の章"),(2,body),(3,renumbered)].map{(chapter,text) in
                Story(url:"",subtitle:"",content:text,novelID:novel,chapterNumber:chapter,downloadDate:Date())
            }
            try db.write{bulk.OverrideStoryListAsset(storyArray:pages)}
        }
        func apply()throws{try db.write{try reducer.applyVerifiedDialogue(receiptID,realm:db)}}
        XCTAssertThrowsError(try apply()){XCTAssertEqual($0 as? Cloud.ProjectionFailure,.incomplete)}
        try reducer.ingest(encoded)
        try replacePersistedPageTwo(renumbered)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm:db,novelID:novel,chapter:2)?.content,renumbered)
        XCTAssertThrowsError(try apply()){XCTAssertEqual($0 as? Cloud.ProjectionFailure,.stalePage)}
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertTrue(db.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        try replacePersistedPageTwo(match)
        try apply();try apply()
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count,1)
        let incoming=try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID.uuidString))
        XCTAssertEqual(incoming.personID,personID.uuidString);XCTAssertEqual(incoming.aiReviewState,"pending")
        let hand=RealmManualDialogueAssignment()
        hand.novelID=novel;hand.chapterNumber=2;hand.contentHash=page.contentHash
        hand.location=range.location;hand.length=range.length;hand.kind="normal"
        try db.write{db.delete(incoming);db.add(hand)}
        try apply()
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count,1)
        XCTAssertEqual(hand.kind,"normal");XCTAssertEqual(hand.aiReviewState,"")
        try db.write{
            db.delete(hand)
            AIAnalysisRealmStore.protectAutoRange(realm:db,novelID:novel,chapter:2,hash:page.contentHash,range:range)
        }
        try apply()
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
    }


    private typealias Boundary = AIReviewCloudBoundary
    private typealias Operation = AIReviewCloudBoundary.Operation

    /// A transport fixture, not a CloudKit emulator: historical snapshot
    /// records can be replaced; immutable operation records cannot.
    private struct ArchivedServer {
        private(set) var legacy: [CKRecord.ID: Data] = [:]
        private(set) var operations: [CKRecord.ID: Data] = [:]
        private(set) var deletions: [CKRecord.ID] = []

        mutating func putLegacy(_ snapshot: CKRecord) throws {
            legacy[snapshot.recordID] = try Self.archive(snapshot)
        }

        mutating func apply(_ batch: (saves: [CKRecord], deletions: [CKRecord.ID])) throws {
            for record in batch.saves {
                if let existing = operations[record.recordID] {
                    guard try Boundary.decode(Self.record(existing)) == Boundary.decode(record) else { throw Boundary.Invalid.reusedID }
                } else {
                    operations[record.recordID] = try Self.archive(record)
                }
            }
            deletions.append(contentsOf: batch.deletions)
            for id in batch.deletions { operations.removeValue(forKey: id); legacy.removeValue(forKey: id) }
        }

        static func archive(_ record: CKRecord) throws -> Data {
            try NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
        }

        static func record(_ bytes: Data) throws -> CKRecord {
            try XCTUnwrap(NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: bytes))
        }
    }

    func testReorderedAndDuplicatedOperationsConvergeWithStaleLegacySnapshotAndFreshThirdStore() throws {
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [RealmManualDialoguePerson.self]))
        let person = RealmManualDialoguePerson()
        person.novelID = "synthetic-novel"; person.name = "仮の名前"
        person.aiReviewState = "pending"
        try db.write { db.add(person) }
        let personID = try XCTUnwrap(UUID(uuidString: person.id))
        let staleLegacy = person.record
        XCTAssertNil(staleLegacy["aiReviewState"])
        XCTAssertEqual(staleLegacy["name"] as? String, "仮の名前")
        let proposalID = UUID()
        let row = Boundary.Row(target: .person, id: personID, novelID: person.novelID, name: person.name, personID: nil, chapter: nil)
        let proposal = Operation(id: proposalID, body: .proposal(row))

        try db.write { person.name = "人が直した名前"; person.aiReviewState = "" }
        let confirmedLegacy = person.record
        XCTAssertEqual(staleLegacy.recordID, confirmedLegacy.recordID)
        XCTAssertEqual(confirmedLegacy["name"] as? String, "人が直した名前")
        let edited = Boundary.Row(target: .person, id: personID, novelID: person.novelID, name: person.name, personID: nil, chapter: nil)
        let confirmation = Operation(id: UUID(), body: .confirm(proposalID: proposalID, edited: edited))
        let rejection = Operation(id: UUID(), body: .reject(proposalID: proposalID))
        let secondID = UUID()
        let assignment = Operation(id: secondID, body: .proposal(.init(target: .assignment, id: UUID(), novelID: person.novelID,
                                      name: nil, personID: personID, chapter: 1)))
        let rejectSecond = Operation(id: UUID(), body: .reject(proposalID: secondID))
        let all = [proposal, confirmation, rejection, assignment, rejectSecond]

        var server = ArchivedServer()
        try server.putLegacy(confirmedLegacy)
        try server.putLegacy(staleLegacy)
        let batch = try Boundary.outbound(all)
        let writes = batch.saves
        // Legacy save/delete operations are not produced by this seam.
        // In particular, a reject is its own CKRecord save, not a deletion of the proposal or legacy row.
        try server.apply(batch)
        try server.apply(Boundary.outbound([rejection]))
        XCTAssertEqual(server.operations.count, all.count)
        XCTAssertTrue(server.deletions.isEmpty)
        XCTAssertNotNil(server.operations[writes[0].recordID])
        XCTAssertNotNil(server.operations[writes[3].recordID])
        let legacy = try ArchivedServer.record(XCTUnwrap(server.legacy[confirmedLegacy.recordID]))
        XCTAssertEqual(legacy["name"] as? String, "仮の名前", "The simulated old path really ended stale")

        // C receives only archived final server state; no access to local reducer history.
        let deliveries = [writes, Array(writes.reversed()) + [writes[0], writes[2]], try server.operations.values.map(ArchivedServer.record)]
        for records in deliveries {
            var replica = Boundary.Reducer()
            for record in records { try replica.ingest(record) }
            let persistedID = try XCTUnwrap(UUID(uuidString: legacy.recordID.recordName))
            let persistedNovel = try XCTUnwrap(legacy["novelID"] as? String)
            XCTAssertFalse(replica.permitsLegacyProjection(for: .person, rowID: persistedID, novelID: persistedNovel))
            XCTAssertTrue(replica.permitsLegacyProjection(for: .person, rowID: UUID(), novelID: persistedNovel))
            XCTAssertEqual(replica.projection(of: proposalID), Boundary.Projection(row: edited, disposition: .confirmed))
            XCTAssertEqual(replica.projection(of: proposalID)?.playable, true)
            XCTAssertEqual(replica.projection(of: secondID)?.disposition, .rejected)
            XCTAssertEqual(replica.projection(of: secondID)?.playable, false)
        }
    }

    func testReceiptWaitsForDependenciesButEmptySuccessIsComplete() throws {
        let personID = UUID(), assignmentID = UUID(), receiptID = UUID(), emptyID = UUID()
        let person = Operation(id: personID, body: .proposal(.init(target: .person, id: UUID(), novelID: "n", name: "甲", personID: nil, chapter: nil)))
        let row: Boundary.Row
        if case .proposal(let value) = person.body { row = value } else { return XCTFail("Invalid fixture") }
        let assignment = Operation(id: assignmentID, body: .proposal(.init(target: .assignment, id: UUID(), novelID: "n", name: nil, personID: row.id, chapter: 2)))
        var reducer = Boundary.Reducer()
        XCTAssertFalse(reducer.receiptIsComplete(receiptID))
        try reducer.ingest(Boundary.encode(.init(id: receiptID, body: .phaseReceipt(novelID: "n", chapter: 2, proposalIDs: [personID, assignmentID]))))
        try reducer.ingest(Boundary.encode(.init(id: emptyID, body: .phaseReceipt(novelID: "n", chapter: 3, proposalIDs: []))))
        XCTAssertTrue(reducer.receiptIsComplete(emptyID))
        XCTAssertFalse(reducer.receiptIsComplete(receiptID))
        try reducer.ingest(Boundary.encode(assignment))
        XCTAssertFalse(reducer.receiptIsComplete(receiptID))
        try reducer.ingest(Boundary.encode(person))
        XCTAssertTrue(reducer.receiptIsComplete(receiptID))
    }

    func testRejectsUnknownVersionAndConflictingDuplicateOperationID() throws {
        let id = UUID()
        let first = Operation(id: id, body: .reject(proposalID: UUID()))
        let valid = try Boundary.encode(first)
        XCTAssertEqual(try Boundary.decode(valid), first)
        let invalid = try Boundary.encode(first)
        invalid["schemaVersion"] = NSNumber(value: 2)
        XCTAssertThrowsError(try Boundary.decode(invalid)) { XCTAssertEqual($0 as? Boundary.Invalid, .envelope) }

        var replica = Boundary.Reducer()
        try replica.ingest(valid)
        try replica.ingest(valid)
        let collision = try Boundary.encode(Operation(id: id, body: .reject(proposalID: UUID())))
        XCTAssertThrowsError(try replica.ingest(collision)) { XCTAssertEqual($0 as? Boundary.Invalid, .reusedID) }
    }
}

extension AIReviewCloudBoundaryTests {
    func testJournalRestartsWithoutLosingPendingSendsOrAdvancingPastBadPages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = Boundary.Journal.configuration(fileURL: dir.appendingPathComponent("review.realm"))
        XCTAssertFalse(AIReviewJournalEntry.shouldIncludeInDefaultSchema())
        XCTAssertFalse(AIReviewJournalPosition.shouldIncludeInDefaultSchema())
        let ordinaryConfig = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        let ordinary = try Realm(configuration: ordinaryConfig)
        XCTAssertFalse(ordinary.schema.objectSchema.contains { $0.className == AIReviewJournalEntry.className() || $0.className == AIReviewJournalPosition.className() })

        let rowID = UUID(), proposalID = UUID(), receiptID = UUID()
        let original = Boundary.Row(target: .person, id: rowID, novelID: "n", name: "仮名", personID: nil, chapter: nil)
        let edited = Boundary.Row(target: .person, id: rowID, novelID: "n", name: "確定名", personID: nil, chapter: nil)
        let proposal = Operation(id: proposalID, body: .proposal(original))
        let confirm = Operation(id: UUID(), body: .confirm(proposalID: proposalID, edited: edited))
        let reject = Operation(id: UUID(), body: .reject(proposalID: proposalID))
        let receipt = Operation(id: receiptID, body: .phaseReceipt(novelID: "n", chapter: 1, proposalIDs: [proposalID]))
        let first = Data([1]), second = Data([2]), third = Data([3])
        let proposalRecord = try Boundary.encode(proposal)
        let confirmRecord = try Boundary.encode(confirm)
        let rejectRecord = try Boundary.encode(reject)
        let receiptRecord = try Boundary.encode(receipt)
        let badRecord = try Boundary.encode(reject)
        badRecord["schemaVersion"] = NSNumber(value: 2)

        try autoreleasepool {
            let journal = Boundary.Journal(realm: try Realm(configuration: config))
            try journal.enqueue([confirm, confirm])
            try journal.receive([receiptRecord, rejectRecord], from: nil, advancingTo: first)
            XCTAssertNil(try journal.rebuild().projection(of: proposalID))
            XCTAssertFalse(try journal.rebuild().receiptIsComplete(receiptID))
            XCTAssertEqual(try journal.outbound(limit: 10).saves.map(\.recordID), [confirmRecord.recordID])
        }
        try autoreleasepool {
            let journal = Boundary.Journal(realm: try Realm(configuration: config))
            XCTAssertEqual(journal.cursor, first)
            XCTAssertEqual(try journal.outbound(limit: 1).saves.map(Boundary.decode), [confirm])
            XCTAssertTrue(try journal.outbound(limit: 0).saves.isEmpty)
            XCTAssertTrue(try journal.outbound(limit: 1).deletions.isEmpty)
            XCTAssertThrowsError(try journal.receive([proposalRecord, badRecord], from: first, advancingTo: second))
            XCTAssertEqual(journal.cursor, first)
            XCTAssertNil(try journal.rebuild().projection(of: proposalID), "A valid leading record must roll back with a bad page")
            XCTAssertThrowsError(try journal.receive([proposalRecord], from: nil, advancingTo: second)) {
                XCTAssertEqual($0 as? Boundary.Journal.Failure, .staleCursor)
            }
            try journal.receive([proposalRecord, rejectRecord, rejectRecord], from: first, advancingTo: second)
            XCTAssertTrue(try journal.rebuild().receiptIsComplete(receiptID))
            XCTAssertEqual(try journal.rebuild().projection(of: proposalID), .init(row: edited, disposition: .confirmed))
            let unknown = CKRecord.ID(recordName: UUID().uuidString, zoneID: Boundary.zoneID)
            XCTAssertThrowsError(try journal.acknowledge([confirmRecord.recordID, unknown])) {
                XCTAssertEqual($0 as? Boundary.Journal.Failure, .unknownAcknowledgement)
            }
            XCTAssertEqual(try journal.outbound(limit: 1).saves.map(\.recordID), [confirmRecord.recordID], "Invalid ack rolls back")
            try journal.acknowledge([confirmRecord.recordID])
            try journal.receive([confirmRecord], from: second, advancingTo: third)
        }
        try autoreleasepool {
            let journal = Boundary.Journal(realm: try Realm(configuration: config))
            XCTAssertEqual(journal.cursor, third)
            XCTAssertTrue(try journal.outbound(limit: 10).saves.isEmpty)
            try journal.enqueue([confirm])
            XCTAssertTrue(try journal.outbound(limit: 10).saves.isEmpty, "Re-enqueuing acknowledged history does not resend")
            XCTAssertEqual(try journal.rebuild().projection(of: proposalID), .init(row: edited, disposition: .confirmed))
        }
    }
}

extension AIReviewCloudBoundaryTests {
    #if DEBUG
    #if targetEnvironment(simulator)
    @MainActor func testManagedBodyCASAndIndependentReaderFenceAssignmentAndABA() async throws {
        typealias Wire = Boundary.IsolatedCurrentAssignmentWire
        typealias Assignment = Boundary.CurrentAssignment
        final class Tagged: CKRecord, @unchecked Sendable {
            var tag = ""
            override var recordChangeTag: String? { tag }
        }
        let run = UUID()
        let container = "iCloud.com.limuraproducts.cloudkitoperationlab", account = String(repeating: "d", count: 64)
        let pin = Boundary.IsolatedIncarnationPin(container: container, environment: "Development", account: account, incarnation: UUID())
        let entitlements: [String: Any] = ["com.apple.developer.icloud-container-environment": "Development",
            "com.apple.developer.icloud-container-identifiers": [container], "com.apple.developer.icloud-services": ["CloudKit"]]
        let novel = "synthetic-current-wire-" + run.uuidString
        let a = "前。「はい」", b = "後。「はい」", n = "「隣」"
        func head(_ text: String, _ chapter: Int) -> Wire.Head {
            .init(page: .init(novelID: novel, chapter: chapter, contentHash: ManualDialogueDetector.hash(text), ruleIdentity: "japanese"),
                  version: 1, token: UUID())
        }
        func copy(_ row: CKRecord, _ tag: String) -> Tagged {
            let new = Tagged(recordType: row.recordType, recordID: row.recordID)
            new["schemaVersion"] = row["schemaVersion"]; new["payload"] = row["payload"]; new.tag = tag
            return new
        }
        var records: [CKRecord.ID: Tagged] = [:], blobs: [UUID: Data] = [:], version = 0, writes = 0
        func replica() throws -> Wire {
            try Wire(pin: pin, run: run, entitlements: entitlements, lease: { true }, privateAccount: { account },
                supportsAtomicZone: { $0 == pin.physicalZone }, fetch: { id in
                    guard let row = records[id] else { throw CKError(.unknownItem) }
                    return copy(row, row.tag)
                }, save: { rows, policy, atomically in
                    XCTAssertEqual(policy, .ifServerRecordUnchanged); XCTAssertTrue(atomically)
                    XCTAssertTrue((1...2).contains(rows.count))
                    writes += 1
                    let conflicts = rows.filter { $0.recordChangeTag != records[$0.recordID]?.recordChangeTag }
                    if !conflicts.isEmpty {
                        return Dictionary(uniqueKeysWithValues: rows.map { ($0.recordID,
                            .failure(CKError(conflicts.contains($0) ? .serverRecordChanged : .batchRequestFailed))) })
                    }
                    var result: [CKRecord.ID: Result<CKRecord, Error>] = [:]
                    for row in rows {
                        version += 1
                        let next = copy(row, "committed-\(version)")
                        records[row.recordID] = next; result[row.recordID] = .success(next)
                    }
                    return result
                })
        }
        func stage(_ id: UUID, _ bytes: Data) throws {
            guard blobs[id] == nil else { throw Wire.Failure.invalid }
            blobs[id] = bytes
        }
        func load(_ id: UUID) throws -> Data { try XCTUnwrap(blobs[id]) }
        let writer = try replica(), reader = try replica(), old = head(a, 1), neighbor = head(n, 2)
        func start(_ h: Wire.Head, _ text: String) throws {
            let bytes = Data(text.utf8)
            let desc = Wire.BodyDescriptor(id: UUID(), byteCount: bytes.count, digest: AIAnalysisSnapshot.digest(text))
            try stage(desc.id, bytes)
            let id = writer.headID(h)
            records[id] = try copy(writer.record(Wire.HeadValue(head: h, writeNonce: UUID(), body: desc), id: id), "seed")
        }
        try start(old, a); try start(neighbor, n)
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        let base = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let types = base.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
            [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let fixture = try IsolatedCurrentStateFixture(objectTypes: types)
        let db = try fixture.open()
        func story(_ chapter: Int, _ text: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: chapter, downloadDate: Date())
        }
        var cleanup: [URL] = []
        defer { for url in cleanup { try? FileManager.default.removeItem(at: url) } }
        func asset(_ stories: [NovelSpeaker.Story]) throws -> CreamAsset {
            let data = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode(stories)))
            let value = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "receiver", data: data))
            cleanup.append(value.filePath)
            return value
        }
        let originalAsset = try asset([story(1, a), story(2, n)])
        let ambientAsset = try asset([story(1, a), story(2, "勝手に変わった隣")])
        let initialURL = originalAsset.filePath, originalBytes = originalAsset.storedData()
        let bulk = RealmStoryBulk()
        bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1); bulk.novelID = novel
        bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = "japanese"
            db.add(book); bulk.storyListAsset = originalAsset; db.add(bulk)
        }
        let authority = try Authority(realm: db, authorizedHead: old)
        let localNeighbor = try Authority(realm: db, authorizedHead: neighbor)
        let localA1 = try authority.captureReceive(old)
        let assignmentStore = try Assignment.Store(realm: db, source: db, projectsEffectiveRows: true)
        let neighborID = writer.headID(neighbor)
        let spot = try XCTUnwrap(ManualDialogueDetector.candidates(a, rule: .japanese).first?.range)
        let oldSlot = Assignment.Slot(page: old.page, location: spot.location, length: spot.length)
        _ = try assignmentStore.edit(oldSlot, .set(.narration), writer: UUID(), head: old)
        let localAssignment = try XCTUnwrap(db.objects(RealmManualDialogueAssignment.self).first)
        XCTAssertTrue(assignmentStore.includesEffectiveRow(localAssignment))
        let oldValue = Assignment.State(slot: oldSlot, stamp: .init(revision: 1, writer: UUID()),
            value: .humanClear, generation: old.token)
        _ = try await writer.commit(oldValue, under: old)
        let oldAssignmentID = try writer.assignmentID(oldValue)
        let capturedAssignment = try XCTUnwrap(records[oldAssignmentID])
        let capturedNeighbor = try XCTUnwrap(records[neighborID])
        let original = try await reader.readManagedBody(page: old, load: load)
        XCTAssertEqual(original.text, a) // Assignment CAS retained descriptor.
        var winning: Wire.Head?
        do {
            _ = try await writer.publishManagedBody(expected: original, newText: "別の案。「はい」", stage: { id, data in
                try stage(id, data)
                winning = try await reader.publishManagedBody(expected: original, newText: b, stage: stage, load: load)
            }, load: load)
            XCTFail("stale body edit was rebased or overwrote winning head")
        } catch { XCTAssertEqual(error as? Wire.Failure, .conflict) }

        let changed = try XCTUnwrap(winning)
        XCTAssertEqual(changed.version, 2)
        XCTAssertEqual(writes, 3)
        do {
            _ = try await reader.readManagedBody(page: old, load: { _ in Data("別。「はい」".utf8) })
            XCTFail("tampered body was accepted")
        } catch { XCTAssertEqual(error as? Wire.Failure, .invalid) }
        do {
            _ = try await reader.readManagedBody(page: old, load: { _ in throw CKError(.unknownItem) })
            XCTFail("missing blob was accepted")
        } catch { XCTAssertEqual((error as? CKError)?.code, .unknownItem) }
        XCTAssertEqual(bulk.storyListAsset?.filePath, initialURL)
        try authority.validateWrite(old)
        let bodyB = try await reader.readManagedBody(page: old, load: load)
        XCTAssertEqual(bodyB.head, changed); XCTAssertEqual(bodyB.text, b)
        do { _ = try await writer.commit(oldValue, under: old); XCTFail("old assignment was revived") }
        catch { XCTAssertEqual(error as? Wire.Failure, .stale) }
        XCTAssertEqual(records[oldAssignmentID]?.tag, capturedAssignment.tag)
        XCTAssertEqual(records[oldAssignmentID]?["payload"] as? Data, capturedAssignment["payload"] as? Data)

        enum Hold: Error { case dirty, rollback }
        let pending = RealmManualDialogueAIOutboundIntent(); pending.id = UUID().uuidString
        try db.write { db.add(pending) }
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {}))
        try db.write { pending.transferred = true }
        var gates = 0
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {
            gates += 1
            if gates == 2 { throw Hold.dirty }
        })) { XCTAssertTrue($0 is Hold) }
        XCTAssertEqual(gates, 2)
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {},
            beforeCommit: { url in cleanup.append(url); throw Hold.rollback })) { XCTAssertTrue($0 is Hold) }
        XCTAssertEqual(bulk.storyListAsset?.filePath, initialURL)
        try authority.validateWrite(old)
        XCTAssertTrue(assignmentStore.includesEffectiveRow(localAssignment))
        try db.write { bulk.storyListAsset = ambientAsset }
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {}))
        XCTAssertEqual(bulk.storyListAsset?.filePath, ambientAsset.filePath)
        try db.write { bulk.storyListAsset = originalAsset }
        XCTAssertEqual(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {},
            beforeCommit: { cleanup.append($0) }), changed)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 1)?.content, b)
        XCTAssertFalse(assignmentStore.includesEffectiveRow(localAssignment))
        let localB = try authority.captureReceive(changed)

        let returned = try await writer.publishManagedBody(expected: bodyB, newText: a, stage: stage, load: load)
        let bodyA2 = try await reader.readManagedBody(page: old, load: load)
        XCTAssertEqual(bodyA2.head, returned)
        XCTAssertEqual(returned.version, 3)
        XCTAssertEqual(returned.page, old.page)
        XCTAssertNotEqual(returned.token, old.token)
        XCTAssertNotEqual(bodyA2.descriptor.id, original.descriptor.id)
        XCTAssertEqual(bodyA2.descriptor.digest, original.descriptor.digest)
        do { _ = try await writer.commit(oldValue, under: old); XCTFail("ABA revived the old assignment") }
        catch { XCTAssertEqual(error as? Wire.Failure, .stale) }
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyA2, local: localA1, requireQuiescent: {}))
        XCTAssertEqual(try authority.receiveManagedBody(bodyA2, local: localB, requireQuiescent: {},
            beforeCommit: { cleanup.append($0) }), returned)
        XCTAssertThrowsError(try authority.receiveManagedBody(bodyB, local: localA1, requireQuiescent: {}))
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 1)?.content, a)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 2)?.content, n)
        XCTAssertFalse(assignmentStore.includesEffectiveRow(localAssignment))
        XCTAssertNil(try assignmentStore.get(oldSlot, head: returned))
        XCTAssertEqual(try Data(contentsOf: initialURL), originalBytes)
        try localNeighbor.validateWrite(neighbor)
        let newerValue = Assignment.State(slot: oldSlot, stamp: .init(revision: 1, writer: UUID()),
            value: .humanClear, generation: returned.token)
        XCTAssertNotEqual(try writer.assignmentID(newerValue), oldAssignmentID)
        _ = try await writer.commit(newerValue, under: returned)
        // Another file-backed peer never received B. It may explicitly
        // accept a freshly revalidated A2 without inventing A1 retirement.
        let missed = try IsolatedCurrentStateFixture(objectTypes: types)
        let gapDB = try missed.open()
        let gapAsset = try asset([story(1, a), story(2, n)])
        let gapBulk = RealmStoryBulk(); gapBulk.id = bulk.id; gapBulk.novelID = novel; gapBulk.chapterNumber = bulk.chapterNumber
        try gapDB.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = "japanese"
            gapDB.add(book); gapBulk.storyListAsset = gapAsset; gapDB.add(gapBulk)
        }
        let gapAuthority = try Authority(realm: gapDB, authorizedHead: old)
        let gapWitness = try gapAuthority.captureReceive(old)
        let gapStore = try Assignment.Store(realm: gapDB, source: gapDB, projectsEffectiveRows: true)
        _ = try gapStore.edit(oldSlot, .set(.narration), writer: UUID(), head: old)
        let gapOldRow = try XCTUnwrap(gapDB.objects(RealmManualDialogueAssignment.self).first)
        XCTAssertTrue(gapStore.includesEffectiveRow(gapOldRow))
        do {
            // New-generation assignment changed the opaque tag after approval.
            _ = try await reader.adoptCurrentGapCheckpoint(approved: bodyA2, load: load, authority: gapAuthority,
                local: gapWitness, requireQuiescent: { XCTFail("old tag authorized apply") })
            XCTFail("old tag was accepted")
        } catch { XCTAssertEqual(error as? Wire.Failure, .stale) }
        do {
            _ = try await reader.adoptCurrentGapCheckpoint(approved: bodyB, load: load, authority: gapAuthority,
                local: gapWitness, requireQuiescent: { XCTFail("late previous generation authorized apply") })
            XCTFail("late body was accepted")
        } catch { XCTAssertEqual(error as? Wire.Failure, .stale) }
        let approval = try await reader.readManagedBody(page: old, load: load)
        do {
            _ = try await reader.adoptCurrentGapCheckpoint(approved: approval, load: { _ in
                throw CKError(.networkFailure)
            }, authority: gapAuthority, local: gapWitness, requireQuiescent: { XCTFail("failed fetch authorized apply") })
            XCTFail("failed fetch accepted")
        } catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        do {
            _ = try await reader.adoptCurrentGapCheckpoint(approved: approval, load: load, authority: gapAuthority,
                local: gapWitness, requireQuiescent: { throw Hold.dirty })
            XCTFail("dirty gap accepted")
        } catch { XCTAssertTrue(error is Hold) }
        try gapAuthority.validateWrite(old)
        let applied = try await reader.adoptCurrentGapCheckpoint(approved: approval, load: load, authority: gapAuthority,
            local: gapWitness, requireQuiescent: {}, beforeCommit: { cleanup.append($0) })
        XCTAssertEqual(applied, returned)
        XCTAssertFalse(gapStore.includesEffectiveRow(gapOldRow))
        XCTAssertFalse(gapOldRow.isInvalidated)
        XCTAssertEqual(gapDB.objects(RealmManualDialogueAssignment.self).count, 1)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: gapDB, novelID: novel, chapter: 2)?.content, n)
        let authorityBytes = try XCTUnwrap(gapDB.objects(AIReviewBodyAuthorityRecord.self).first?.payload)
        let authorityJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: authorityBytes) as? [String: Any])
        XCTAssertNil(authorityJSON["transition"])
        XCTAssertEqual(gapDB.objects(AIReviewBodyAuthorityRecord.self).count, 1)
        let reread = try await reader.readManagedBody(page: old, load: load)
        XCTAssertEqual(reread.predecessor, changed)
        let unchanged = try await reader.readManagedBody(page: neighbor, load: load)
        XCTAssertEqual(unchanged.head, neighbor); XCTAssertEqual(unchanged.text, n)
        XCTAssertEqual(records[neighborID]?.tag, capturedNeighbor.tag)
        XCTAssertEqual(try load(original.descriptor.id), Data(a.utf8))
        XCTAssertEqual(writes, 5)
    }

    @MainActor func testCurrentAssignmentWireSavesChangingHeadAtomicallyAndRejoinsConflict() async throws {
        typealias Wire = Boundary.IsolatedCurrentAssignmentWire
        typealias Assignment = Boundary.CurrentAssignment
        final class Tagged: CKRecord, @unchecked Sendable {
            var tag = ""
            override var recordChangeTag: String? { tag }
        }
        let run = UUID(), generation = UUID()
        let container = "iCloud.com.limuraproducts.cloudkitoperationlab", account = String(repeating: "b", count: 64)
        let pin = Boundary.IsolatedIncarnationPin(container: container, environment: "Development", account: account, incarnation: UUID())
        let page = Boundary.PageProof(novelID: "synthetic-current-wire-" + run.uuidString, chapter: 1,
            contentHash: ManualDialogueDetector.hash("「一」"), ruleIdentity: "japanese")
        let head = Wire.Head(page: page, version: 1, token: generation)
        let slot = Assignment.Slot(page: page, location: 0, length: 3), writer = UUID()
        let draft = Assignment.State(slot: slot, stamp: .init(revision: 9, writer: writer),
            value: .candidate(id: UUID(), speaker: .voice("AI"), rejected: false), generation: generation)
        let clear = Assignment.State(slot: slot, stamp: .init(revision: 1, writer: writer),
            value: .humanClear, generation: generation)
        let entitlements: [String: Any] = ["com.apple.developer.icloud-container-environment": "Development",
            "com.apple.developer.icloud-container-identifiers": [container], "com.apple.developer.icloud-services": ["CloudKit"]]
        var disk: [CKRecord.ID: Tagged] = [:], tagID = 0, saves = 0
        var beforeSave: (() throws -> Void)?
        var atomic = true
        func copy(_ row: CKRecord, tag: String) -> Tagged {
            let value = Tagged(recordType: row.recordType, recordID: row.recordID)
            value["schemaVersion"] = row["schemaVersion"]; value["payload"] = row["payload"]; value.tag = tag
            return value
        }
        let wire = try Wire(pin: pin, run: run, entitlements: entitlements, lease: { true },
            privateAccount: { account }, supportsAtomicZone: { zone in zone == pin.physicalZone && atomic },
            fetch: { id in
                guard let row = disk[id] else { throw CKError(.unknownItem) }
                return copy(row, tag: row.tag)
            }, save: { rows, policy, atomically in
                XCTAssertTrue(atomically)
                XCTAssertEqual(policy, .ifServerRecordUnchanged)
                XCTAssertEqual(rows.count, 2)
                XCTAssertTrue(rows.allSatisfy { $0.recordID.zoneID == pin.physicalZone })
                saves += 1
                if let hook = beforeSave { beforeSave = nil; try hook() }
                let conflicts = rows.filter { $0.recordChangeTag != disk[$0.recordID]?.recordChangeTag }
                if !conflicts.isEmpty {
                    return Dictionary(uniqueKeysWithValues: rows.map { row in
                        (row.recordID, .failure(CKError(conflicts.contains { $0.recordID == row.recordID } ? .serverRecordChanged : .batchRequestFailed)))
                    })
                }
                var output: [CKRecord.ID: Result<CKRecord, Error>] = [:]
                for row in rows {
                    tagID += 1
                    let next = copy(row, tag: "real-tag-" + String(tagID))
                    disk[row.recordID] = next; output[row.recordID] = .success(next)
                }
                return output
            })
        let h = wire.headID(head), s = try wire.assignmentID(draft)
        let initial = Wire.HeadValue(head: head, writeNonce: UUID())
        disk[h] = try copy(wire.record(initial, id: h), tag: "initial-tag")
        atomic = false
        do { _ = try await wire.commit(draft, under: head); XCTFail("nonatomic zone accepted") }
        catch { XCTAssertEqual(error as? Wire.Failure, .scope) }
        XCTAssertEqual(saves, 0)
        atomic = true
        let first = try await wire.commit(draft, under: head)
        XCTAssertEqual(first, draft)
        let updated = try JSONDecoder().decode(Wire.HeadValue.self, from: XCTUnwrap(disk[h]?["payload"] as? Data))
        XCTAssertEqual(updated.head, initial.head)
        XCTAssertNotEqual(updated.writeNonce, initial.writeNonce)

        beforeSave = { disk[s] = try copy(wire.record(clear, id: s), tag: "competing-clear") }
        let converged = try await wire.commit(draft, under: head)
        XCTAssertEqual(converged, clear)
        XCTAssertEqual(saves, 3)

        let replacement = Wire.Head(page: page, version: 2, token: UUID())
        let priorBytes = try XCTUnwrap(disk[s]?["payload"] as? Data)
        beforeSave = { disk[h] = try copy(wire.record(Wire.HeadValue(head: replacement, writeNonce: UUID()), id: h), tag: "head-replaced") }
        do { _ = try await wire.commit(draft, under: head); XCTFail("old head committed after replacement") }
        catch { XCTAssertEqual(error as? Wire.Failure, .stale) }
        XCTAssertEqual(saves, 4)
        XCTAssertEqual(disk[s]?["payload"] as? Data, priorBytes)
        XCTAssertNotEqual(try wire.assignmentID(.init(slot: slot, stamp: draft.stamp, value: draft.value, generation: replacement.token)), s)
    }

    @MainActor func testCurrentAssignmentFeedsNormalEffectivePlaybackWithoutLegacyOutbox() throws {
        typealias Retirement = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias Assignment = Boundary.CurrentAssignment
        let base = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let types = base.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type }
        let novel = "synthetic-app-current-" + UUID().uuidString
        let body = "前。「一」「隣」"
        let rule = DialogueDetectionRule.japanese
        let proof = Boundary.PageProof(novelID: novel, chapter: 1, contentHash: ManualDialogueDetector.hash(body), ruleIdentity: rule.rawValue)
        let head = Retirement.Head(page: proof, version: 1, token: UUID())
        let me = UUID(), peer = UUID()
        let slots = ManualDialogueDetector.candidates(body, rule: rule).map { Assignment.Slot(page: proof, location: $0.range.location, length: $0.range.length) }
        func replica() throws -> (Realm, Assignment.Store) {
            let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion,
                                                    objectTypes: types + [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]))
            try db.write {
                let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
                db.add(book)
                RealmStoryBulk.SetStoryWith(realm: db, story: .init(url: "", subtitle: "", content: body, novelID: novel, chapterNumber: 1, downloadDate: Date()))
                for id in ["draft", "hand", "neighbor"] {
                    let v = RealmSpeakerSetting(); v.name = id; v.voiceIdentifier = id; db.add(v)
                }
            }
            _ = try Retirement(realm: db, authorizedHead: head)
            return (db, try Assignment.Store(realm: db, source: db, projectsEffectiveRows: true))
        }
        let (a, left) = try replica(), (b, right) = try replica()
        func voices(_ db: Realm) -> [String] {
            let projection = try! Assignment.Store(realm: db, source: db, projectsEffectiveRows: true)
            let settings = try! projection.loadEffective(novelID: novel, cache: .init())
            return settings.prepare(content: body, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "normal"))?
                .intervals.map { $0.speaker.voiceIdentifier } ?? []
        }
        let adjacent = try left.edit(slots[1], .set(.voice("neighbor")), writer: me, head: head)
        try right.merge(adjacent, head: head)
        let draft = try right.edit(slots[0], .propose(UUID(), .voice("draft")), writer: peer, head: head)
        XCTAssertEqual(voices(b), ["draft", "neighbor"])
        XCTAssertEqual(b.objects(RealmManualDialogueAssignment.self).filter("aiReviewState = 'pending'").count, 1)
        let hand = try left.edit(slots[0], .set(.voice("hand")), writer: me, head: head)
        try left.merge(draft, head: head)
        try right.merge(hand, head: head)
        XCTAssertEqual(voices(a), ["hand", "neighbor"])
        XCTAssertEqual(voices(b), ["hand", "neighbor"])
        XCTAssertEqual(b.objects(RealmManualDialogueAssignment.self).filter("aiReviewState = 'pending'").count, 0)
        let cleared = try left.edit(slots[0], .clear, writer: me, head: head)
        // Fake delivery orders leave the ordinary rows and renderer converged.
        for packet in [draft, cleared, hand, cleared] { try right.merge(packet, head: head) }
        for packet in [cleared, hand, draft] { try left.merge(packet, head: head) }
        XCTAssertEqual(voices(a), ["neighbor"])
        XCTAssertEqual(voices(b), ["neighbor"])
        XCTAssertEqual(a.objects(RealmManualDialogueAssignment.self).count, 1)
        XCTAssertEqual(b.objects(RealmManualDialogueAssignment.self).count, 1)
        XCTAssertTrue(a.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        XCTAssertTrue(b.objects(RealmManualDialogueAIOutboundIntent.self).isEmpty)
        let reopenedDB = try Realm(configuration: a.configuration)
        let reopened = try Assignment.Store(realm: reopenedDB, source: reopenedDB, projectsEffectiveRows: true)
        XCTAssertEqual(try reopened.get(slots[0], head: head), cleared)
        XCTAssertEqual(try reopened.get(slots[1], head: head), adjacent)
        let fresh = try reopened.edit(slots[0], .set(.voice("hand")), writer: me, head: head)
        let marker = try XCTUnwrap(a.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slots[0].key))
        XCTAssertFalse(String(decoding: marker.payload, as: UTF8.self).contains("\"hand\""))
        XCTAssertThrowsError(try JSONDecoder().decode(Assignment.State.self, from: marker.payload))
        XCTAssertEqual(try reopened.get(slots[0], head: head), fresh)
        let personSlot = try XCTUnwrap(a.objects(RealmManualDialogueAssignment.self).first(where: { $0.speakerID == "hand" }))
        // Simulate an unversioned write. Even though the alternate voice is
        // valid, it cannot produce a wire snapshot under the old revision.
        try a.write { personSlot.speakerID = "draft" }
        XCTAssertThrowsError(try reopened.get(slots[0], head: head))
        XCTAssertThrowsError(try reopened.merge(draft, head: head))
        XCTAssertFalse(reopened.includesEffectiveRow(personSlot))
        XCTAssertEqual(try reopened.get(slots[1], head: head), adjacent)
        try a.write { a.delete(personSlot) }
        XCTAssertThrowsError(try reopened.get(slots[0], head: head))
        XCTAssertThrowsError(try reopened.edit(slots[0], .clear, writer: me, head: head))
        XCTAssertEqual(voices(a), ["neighbor"])
        let remoteProposal = UUID()
        let remoteDraft = try Assignment.Edit.propose(remoteProposal, .voice("draft")).state(
            slot: slots[0], existing: nil, writer: peer, generation: head.token)
        let (c, third) = try replica()
        try third.merge(remoteDraft, head: head)
        let rejected = try third.edit(slots[0], .reject(remoteProposal, remoteDraft.stamp), writer: me, head: head)
        XCTAssertTrue(c.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertEqual(try third.get(slots[0], head: head), rejected)
        XCTAssertEqual(try third.merge(remoteDraft, head: head), rejected)
        let rejectionMarker = try XCTUnwrap(c.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slots[0].key))
        XCTAssertFalse(String(decoding: rejectionMarker.payload, as: UTF8.self).contains("\"draft\""))
    }

    @MainActor func testBodyABAHidesUncleanedAssignmentAndZeroReceipt() throws {
        typealias Retirement = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias Assignment = Boundary.CurrentAssignment
        let schemaSource = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let types = schemaSource.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type }
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion,
                                                objectTypes: types + [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]))
        let novel = "synthetic-uncleaned-aba-" + UUID().uuidString
        let rule = DialogueDetectionRule.japanese
        let a = "太郎は言った。「おはよう」「手動」", b = "次郎は言った。「おはよう」「手動」", neighbor = "「隣」"
        func story(_ text: String, _ chapter: Int = 1) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: chapter, downloadDate: Date())
        }
        func page(_ text: String, _ chapter: Int = 1) -> Boundary.PageProof {
            .init(novelID: novel, chapter: chapter, contentHash: ManualDialogueDetector.hash(text), ruleIdentity: rule.rawValue)
        }
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
            book.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel, chapterNumber: 2)
            db.add(book)
            for (id, label) in [("old", "Synthetic Old A"), ("new", "Synthetic New A"), ("neighbor", "Synthetic Neighbor")] {
                let person = RealmManualDialoguePerson(); person.id = "person-" + id; person.novelID = novel
                person.name = label; person.speakerID = id; db.add(person)
            }
            for name in ["old", "new", "neighbor", "unowned"] {
                let speaker = RealmSpeakerSetting(); speaker.name = name; speaker.voiceIdentifier = name; db.add(speaker)
            }
            RealmStoryBulk.SetStoryWith(realm: db, story: story(a))
            RealmStoryBulk.SetStoryWith(realm: db, story: story(neighbor, 2))
        }
        let pa = page(a), pb = page(b), pn = page(neighbor, 2)
        XCTAssertEqual(RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1),
                       RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 2))
        let a1 = Retirement.Head(page: pa, version: 1, token: UUID())
        let n = Retirement.Head(page: pn, version: 1, token: UUID())
        let authority = try Retirement(realm: db, authorizedHead: a1)
        _ = try Retirement(realm: db, authorizedHead: n)
        let store = try Assignment.Store(realm: db, source: db, projectsEffectiveRows: true)
        let flow = try AIAnalysisRealmStore.IsolatedCurrentPhase(realm: db)
        func slot(_ proof: Boundary.PageProof, _ body: String) throws -> Assignment.Slot {
            let quote = try XCTUnwrap(ManualDialogueDetector.candidates(body, rule: rule).first?.range)
            return .init(page: proof, location: quote.location, length: quote.length)
        }
        let sa = try slot(pa, a), sn = try slot(pn, neighbor), w = UUID()
        let old = try store.edit(sa, .set(.person("person-old")), writer: w, head: a1)
        let neighborState = try store.edit(sn, .set(.person("person-neighbor")), writer: w, head: n)
        func audible(_ text: String, _ page: Int) throws -> [String] {
            let selected = try store.loadEffective(novelID: novel, cache: .init(), page: page)
            return selected.prepare(content: text, page: page, sections: [], fallback: SpeakerSetting(voiceIdentifier: "normal"))?
                .intervals.map { $0.speaker.voiceIdentifier } ?? []
        }
        XCTAssertEqual(try audible(a, 1), ["old"])
        XCTAssertEqual(try audible(neighbor, 2), ["neighbor"])
        let preview = try XCTUnwrap(ManualDialogueViewController.makeIsolatedPreview(realm: db, novelID: novel, currentState: store))
        let nearby = try XCTUnwrap(ManualDialogueViewController.makeIsolatedPreview(realm: db, novelID: novel, chapter: 2, currentState: store))
        preview.loadViewIfNeeded(); nearby.loadViewIfNeeded()
        func shows(_ label: String, in editor: ManualDialogueViewController) -> Bool {
            editor.isolatedPreviewSpokenLabels.contains { $0.contains(label) }
        }
        XCTAssertEqual(preview.isolatedPreviewSpokenLabels.count, 2)
        XCTAssertTrue(shows("Synthetic Old A", in: preview))
        XCTAssertTrue(shows("Synthetic Neighbor", in: nearby))
        let oldZero = UUID(), nZero = UUID()
        try flow.complete(pa, .dialogue, attempt: oldZero, head: a1)
        try flow.complete(pn, .dialogue, attempt: nZero, head: n)
        try db.write { RealmStoryBulk.SetStoryWith(realm: db, story: story(b)) }
        let oldProof = try authority.recordExplicitReplacement(expected: a1, replacement: pb)
        let oldPlan = try authority.inventory(oldProof)
        try db.write { RealmStoryBulk.SetStoryWith(realm: db, story: story(a)) }
        let a2 = try authority.recordExplicitReplacement(expected: oldProof.replacement, replacement: pa).replacement
        let receiptID = AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: 1, contentHash: pa.contentHash, rule: rule.rawValue, mode: .dialogue)
        XCTAssertNotNil(db.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: sa.key))
        XCTAssertEqual(db.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: receiptID)?.runID, oldZero.uuidString)
        XCTAssertNil(try store.get(sa, head: a2))
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1").count, 1)
        XCTAssertEqual(try audible(a, 1), [])
        preview.refreshIsolatedPreview(); nearby.refreshIsolatedPreview()
        XCTAssertEqual(preview.isolatedPreviewSpokenLabels.count, 2)
        XCTAssertFalse(shows("Synthetic Old A", in: preview))
        XCTAssertTrue(shows("Synthetic Neighbor", in: nearby))
        XCTAssertEqual(try audible(neighbor, 2), ["neighbor"])
        XCTAssertNil(try flow.currentAttempt(pa, .dialogue, head: a2))
        XCTAssertThrowsError(try store.merge(old, head: a2)) // Payload itself still names A1.
        XCTAssertThrowsError(try flow.settle(pa, .dialogue, attempt: oldZero, accept: true, head: a2))
        XCTAssertThrowsError(try flow.complete(pa, .dialogue, attempt: oldZero, head: a1))
        XCTAssertThrowsError(try flow.complete(pa, .dialogue, attempt: oldZero, head: a2))
        let candidate = try store.edit(sa, .propose(UUID(), .person("person-new")), writer: w, head: a2)
        XCTAssertEqual(try audible(a, 1), ["new"])
        let new = try store.edit(sa, .set(.person("person-new")), writer: w, head: a2)
        XCTAssertNotEqual(candidate, new)
        preview.refreshIsolatedPreview()
        XCTAssertTrue(shows("Synthetic New A", in: preview))
        XCTAssertFalse(shows("Synthetic Old A", in: preview))
        let existing = RealmManualDialogueAssignment()
        let otherRange = ManualDialogueDetector.candidates(a, rule: rule)[1].range
        let otherSlot = Assignment.Slot(page: pa, location: otherRange.location, length: otherRange.length)
        try db.write {
            existing.novelID = novel; existing.chapterNumber = 1; existing.contentHash = pa.contentHash
            existing.location = otherRange.location; existing.length = otherRange.length
            existing.kind = "speaker"; existing.speakerID = "unowned"; db.add(existing)
        }
        XCTAssertThrowsError(try store.edit(otherSlot, .clear, writer: w, head: a2)) {
            XCTAssertEqual($0 as? Assignment.Failure, .collision)
        }
        XCTAssertNil(try store.get(otherSlot, head: a2))
        XCTAssertEqual(try audible(a, 1), ["new", "unowned"])
        let newZero = UUID()
        try flow.complete(pa, .dialogue, attempt: newZero, head: a2)
        XCTAssertThrowsError(try authority.clean(oldProof, approved: oldPlan))
        XCTAssertThrowsError(try store.merge(old, head: a1))
        XCTAssertThrowsError(try store.merge(old, head: a1))
        XCTAssertThrowsError(try authority.clean(oldProof, approved: oldPlan))
        XCTAssertEqual(try store.get(sa, head: a2), new)
        XCTAssertEqual(try flow.currentAttempt(pa, .dialogue, head: a2), newZero)
        XCTAssertEqual(try store.get(sn, head: n), neighborState)
        XCTAssertEqual(try flow.currentAttempt(pn, .dialogue, head: n), nZero)
        let cleared = try store.edit(sa, .clear, writer: w, head: a2)
        XCTAssertEqual(try store.merge(candidate, head: a2), cleared)
        preview.refreshIsolatedPreview(); nearby.refreshIsolatedPreview()
        XCTAssertEqual(preview.isolatedPreviewSpokenLabels.count, 2)
        XCTAssertFalse(shows("Synthetic Old A", in: preview))
        XCTAssertFalse(shows("Synthetic New A", in: preview))
        XCTAssertTrue(shows("Synthetic Neighbor", in: nearby))
        XCTAssertEqual(db.objects(AIReviewCurrentAssignmentRecord.self).count, 2)
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count, 2)
    }

    @MainActor func testBodyRetirementRequiresExplicitPersistedReplacementAndRejectsABA() throws {
        typealias Retirement = AIAnalysisRealmStore.IsolatedBodyRetirement
        let schemaSource = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let types = schemaSource.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type }
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion,
                                                objectTypes: types + [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]))
        let novel = "synthetic-body-head-" + UUID().uuidString
        let rule = DialogueDetectionRule.japanese
        let a = "太郎は言った。「おはよう」", b = "次郎は言った。「おはよう」"
        func story(_ text: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: 1, downloadDate: Date())
        }
        func page(_ text: String) -> Boundary.PageProof {
            .init(novelID: novel, chapter: 1, contentHash: ManualDialogueDetector.hash(text), ruleIdentity: rule.rawValue)
        }
        let pa = page(a), pb = page(b)
        XCTAssertEqual(ManualDialogueDetector.candidates(a, rule: rule).map(\.range),
                       ManualDialogueDetector.candidates(b, rule: rule).map(\.range))
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
            db.add(book)
            RealmStoryBulk.SetStoryWith(realm: db, story: story(a))
        }
        let headA = Retirement.Head(page: pa, version: 1, token: UUID())
        let authority = try Retirement(realm: db, authorizedHead: headA)
        try db.write { _ = RealmStoryBulk.SetStoryArrayWith_new2(realm: db, novelID: novel, storyArray: [story(b)]) }
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 1)?.content, a)
        XCTAssertThrowsError(try authority.recordExplicitReplacement(expected: headA, replacement: pb))
        XCTAssertNoThrow(try authority.validateWrite(headA))

        let flow = try AIAnalysisRealmStore.IsolatedCurrentPhase(realm: db)
        let pending = UUID(), confirmed = UUID(), shared = UUID(), candidateLinked = UUID(), attempt = UUID()
        try flow.complete(pa, .people, attempt: attempt, births: [pending, confirmed, shared, candidateLinked].map { .init(id: $0, name: "太郎", aliases: []) }, head: headA)
        typealias Assignment = Boundary.CurrentAssignment
        let assignments = try Assignment.Store(realm: db, source: db)
        let separate = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [AIReviewCurrentAssignmentRecord.self]))
        XCTAssertThrowsError(try Assignment.Store(realm: separate, source: db))
        let quote = try XCTUnwrap(ManualDialogueDetector.candidates(a, rule: rule).first?.range)
        let slotA = Assignment.Slot(page: pa, location: quote.location, length: quote.length)
        let slotB = Assignment.Slot(page: pb, location: quote.location, length: quote.length)
        let w = UUID()
        let oldCandidate = try assignments.edit(slotA, .set(.person(pending.uuidString)), writer: w, head: headA)
        let oldAssignment = RealmManualDialogueAssignment(), currentAssignment = RealmManualDialogueAssignment()
        try db.write {
            db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: confirmed.uuidString)?.aiReviewState = ""
            oldAssignment.novelID = novel; oldAssignment.chapterNumber = 1; oldAssignment.contentHash = pa.contentHash
            oldAssignment.kind = "person"; oldAssignment.personID = pending.uuidString; db.add(oldAssignment)
            RealmStoryBulk.SetStoryWith(realm: db, story: story(b))
        }
        let transition = try authority.recordExplicitReplacement(expected: headA, replacement: pb)
        let headB = transition.replacement
        XCTAssertEqual(headB.version, 2)
        XCTAssertNotEqual(headA.token, headB.token)
        XCTAssertThrowsError(try authority.validateWrite(headA))
        XCTAssertThrowsError(try authority.recordExplicitReplacement(expected: headA, replacement: pb))
        XCTAssertThrowsError(try assignments.merge(oldCandidate, head: headA))
        XCTAssertThrowsError(try assignments.edit(slotB, .set(.narration), writer: w)) // No implicit authority.
        XCTAssertThrowsError(try flow.complete(pa, .people, attempt: attempt, head: headA))
        XCTAssertThrowsError(try flow.settle(pa, .people, attempt: attempt, accept: false, head: headA))
        try flow.complete(pb, .people, attempt: UUID(), people: [shared], head: headB)
        try assignments.edit(slotB, .set(.person(candidateLinked.uuidString)), writer: w, head: headB)
        try db.write {
            currentAssignment.novelID = novel; currentAssignment.chapterNumber = 1; currentAssignment.contentHash = pb.contentHash
            db.add(currentAssignment)
        }
        let plan = try authority.inventory(transition)
        XCTAssertEqual(plan.assignments, [oldAssignment.id])
        XCTAssertEqual(plan.phaseReceipts, [AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: 1, contentHash: pa.contentHash, rule: rule.rawValue, mode: .people)])
        XCTAssertEqual(plan.pendingPeople, [pending.uuidString])
        XCTAssertEqual(plan.candidateAssignments, [slotA.key])
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 2) // Planning is nonmutating.
        let freshReader = try Retirement(realm: db, authorizedHead: headB)
        XCTAssertThrowsError(try Retirement(realm: db, authorizedHead: .init(page: pb, version: 2, token: UUID())))
        XCTAssertEqual(try freshReader.inventory(transition), plan)
        let edge = RealmManualDialogueAssignment()
        try freshReader.withAuthorizedWrite(headB) {
            edge.novelID = novel; edge.chapterNumber = 1; edge.contentHash = pb.contentHash
            edge.kind = "person"; edge.personID = pending.uuidString; db.add(edge)
        }
        XCTAssertThrowsError(try authority.clean(transition, approved: plan)) { XCTAssertEqual($0 as? Retirement.Failure, .stale) }
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 3)
        try db.write { db.delete(edge) } // Restore only the synthetic fixture.
        let oldID = oldAssignment.id, currentID = currentAssignment.id
        try authority.clean(transition, approved: plan)
        XCTAssertNil(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: oldID))
        XCTAssertNotNil(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: currentID))
        XCTAssertNil(db.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slotA.key))
        XCTAssertNotNil(db.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slotB.key))
        XCTAssertNotNil(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidateLinked.uuidString))
        XCTAssertNil(db.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: plan.phaseReceipts[0]))
        XCTAssertNotNil(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: pending.uuidString))
        XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: confirmed.uuidString)?.aiReviewState, "")
        let stale = RealmManualDialogueAssignment(); stale.id = oldID
        XCTAssertThrowsError(try freshReader.withAuthorizedWrite(headA) { db.add(stale) })
        XCTAssertNil(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: oldID))

        // Observing old bytes on a lagging replica (simulated by setting the
        // source back without issuing an authoritative head transition) does
        // not make B a cleanup candidate or let the old A generation write.
        try db.write { RealmStoryBulk.SetStoryWith(realm: db, story: story(a)) }
        XCTAssertThrowsError(try authority.inventory(transition))
        XCTAssertThrowsError(try authority.validateWrite(headA))
        XCTAssertThrowsError(try authority.validateWrite(headB))
        let newerA = try authority.recordExplicitReplacement(expected: headB, replacement: pa).replacement
        XCTAssertEqual(newerA.version, 3)
        XCTAssertNotEqual(newerA.token, headA.token)
        XCTAssertThrowsError(try authority.validateWrite(headA))
        XCTAssertThrowsError(try authority.inventory(transition))
        XCTAssertNoThrow(try authority.validateWrite(newerA))
        XCTAssertThrowsError(try assignments.merge(oldCandidate, head: headA))
        XCTAssertThrowsError(try flow.complete(pa, .people, attempt: attempt, head: headA))
        try assignments.edit(slotA, .clear, writer: w, head: newerA)
        let newZero = UUID()
        try flow.complete(pa, .dialogue, attempt: newZero, head: newerA)
        XCTAssertThrowsError(try authority.clean(transition, approved: plan))
        XCTAssertThrowsError(try assignments.merge(oldCandidate, head: headA))
        XCTAssertThrowsError(try assignments.merge(oldCandidate, head: headA))
        XCTAssertThrowsError(try authority.clean(transition, approved: plan))
        XCTAssertEqual(try assignments.get(slotA, head: newerA)?.value, .humanClear)
        let zeroID = AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: 1, contentHash: pa.contentHash, rule: rule.rawValue, mode: .dialogue)
        XCTAssertEqual(db.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: zeroID)?.runID, newZero.uuidString)
        try freshReader.withAuthorizedWrite(newerA) {
            stale.novelID = novel; stale.chapterNumber = 1; stale.contentHash = pa.contentHash; db.add(stale)
        }
        XCTAssertThrowsError(try authority.clean(transition, approved: plan))
        XCTAssertNotNil(db.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: oldID))
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 2)
    }

    #if IRODORI_LOCAL_AUTHORED_PREVIEW
    @MainActor func testDeveloperAuthoredProfileRequiresExplicitActionAndCreatesOnlyFreshSyntheticBook() throws {
        let ordinary = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let classes = ordinary.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
            [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let fixture = try IsolatedCurrentStateFixture(objectTypes: classes)
        let local = try fixture.open()
        XCTAssertFalse(DeveloperAuthoredProfile.selectedBundle)
        XCTAssertFalse(DeveloperAuthoredProfile.offersCreation)
        XCTAssertFalse(DeveloperAuthoredProfile.canCreate(realm: local, profileAllowed: true, explicitlyRequested: false))
        XCTAssertFalse(DeveloperAuthoredProfile.canCreate(realm: local, profileAllowed: false, explicitlyRequested: true))
        XCTAssertTrue(DeveloperAuthoredProfile.canCreate(realm: local, profileAllowed: true, explicitlyRequested: true))
        XCTAssertFalse(DeveloperAuthoredProfile.preflightDescription.isEmpty)
        XCTAssertThrowsError(try DeveloperAuthoredProfile.createConfirmed(in: local)) // unsigned ordinary test host cannot opt in
        XCTAssertThrowsError(try DeveloperAuthoredProfile.createFreshTestBook(in: ordinary))
        let original = RealmNovel(); original.novelID = "synthetic-unmanaged-" + UUID().uuidString; original.type = .UserCreated
        try local.write { local.add(original) }
        XCTAssertEqual(local.objects(RealmNovel.self).count, 1)
        // Exact factored action body, invoked only after the Settings alert.
        let book = try DeveloperAuthoredProfile.createFreshTestBook(in: local)
        XCTAssertTrue(book.hasPrefix(DeveloperAuthoredProfile.bookPrefix))
        XCTAssertEqual(local.objects(RealmNovel.self).count, 2)
        XCTAssertTrue(AIAnalysisRealmStore.IsolatedAuthoredEnrollment.hasMarker(local, novel: book, chapter: 1))
        XCTAssertFalse(AIAnalysisRealmStore.IsolatedAuthoredEnrollment.hasMarker(local, novel: original.novelID, chapter: 1))
        XCTAssertTrue(local.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertTrue(local.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        XCTAssertThrowsError(try ManualDialogueStore.export(realm: local, novelIDs: [book]))
        XCTAssertNoThrow(try ManualDialogueStore.export(realm: local, novelIDs: [original.novelID]))
        let text = try XCTUnwrap(DialogueRuleStore.persistedStory(realm: local, novelID: book, chapter: 1)).content
        let range = try XCTUnwrap(ManualDialogueDetector.candidates(text, rule: .japanese).first?.range)
        try local.write {
            try ManualDialogueStore.setDialogueRanges(realm: local, novelID: book, chapter: 1,
                hash: ManualDialogueDetector.hash(text), ranges: [range], kind: "normal", personID: "", speakerID: "")
        }
        XCTAssertNotNil(ManualDialogueSettings.load(realm: local, novelID: book, cache: .init()).byPage[1]?.first)
    }
    #endif

    @MainActor func testManagedBackupRestoreAndFullCopyDeclineBeforeAnyMutation() throws {
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias Enrollment = AIAnalysisRealmStore.IsolatedAuthoredEnrollment
        let ordinary = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let types = ordinary.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
            [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let fixture = try IsolatedCurrentStateFixture(objectTypes: types)
        let managed = try fixture.open()
        let novel = "synthetic-backup-managed-" + UUID().uuidString
        let unrelated = "synthetic-backup-ordinary-" + UUID().uuidString
        let text = "前。「おはよう」"
        let head = Authority.Head(page: .init(novelID: novel, chapter: 1, contentHash: ManualDialogueDetector.hash(text),
            ruleIdentity: DialogueDetectionRule.japanese.rawValue), version: 1, token: UUID())
        let body = NovelSpeaker.Story(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: 1, downloadDate: Date())
        let bytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode([body])))
        let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "guard", data: bytes))
        let assetURL = asset.filePath
        defer { try? FileManager.default.removeItem(at: assetURL) }
        let bulk = RealmStoryBulk(); bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1); bulk.novelID = novel
        bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
        let protected = RealmManualDialoguePerson(); protected.novelID = novel; protected.name = "確定済み"
        let book = RealmNovel(); book.novelID = novel; book.title = "元の題名"
        book.type = .UserCreated; book.dialogueDetectionRuleRaw = DialogueDetectionRule.japanese.rawValue
        try managed.write { managed.add(book); managed.add(protected); bulk.storyListAsset = asset; managed.add(bulk) }
        let authority = try Authority(realm: managed, authorizedHead: head)
        try Enrollment.enroll(authority, head: head)
        try Enrollment.pause(managed, novel: novel, chapter: 1)
        XCTAssertTrue(managed.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertTrue(managed.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        let sourcePerson = RealmManualDialoguePerson(); sourcePerson.novelID = unrelated; sourcePerson.name = "他の本"
        try ordinary.write { ordinary.add(sourcePerson) }
        let ordinaryBackup = try ManualDialogueStore.export(realm: ordinary)
        // An enrolled page with no rows at all is still not portable.
        XCTAssertThrowsError(try ManualDialogueStore.export(realm: try fixture.open()))
        XCTAssertThrowsError(try ManualDialogueStore.export(realm: managed, novelIDs: [novel]))
        XCTAssertThrowsError(try RealmToRealmCopyTool.DoCopy(from: managed, to: ordinary, progress: { _ in }))
        XCTAssertThrowsError(try RealmToRealmCopyTool.DoCopy(from: ordinary, to: managed, progress: { _ in }))
        XCTAssertEqual(ordinary.objects(RealmManualDialoguePerson.self).count, 1)
        XCTAssertEqual(managed.objects(RealmManualDialoguePerson.self).count, 1)

        var notices: [String] = []
        let package: NSDictionary = ["data_version": "2.1.0",
            "bookshelf": ["無視される破損行", ["novelID": novel, "type": 2, "title": "復元で上書き"]]]
        RealmUtil.withTemporaryRealmForTesting(configuration: managed.configuration) {
            XCTAssertNil(NovelSpeakerUtility.CreateBackupData(forNovelIDArray: [novel], forStorySaveNovelIDArray: [novel],
                isOnlyNovelData: true, progress: { notices.append($0) }))
            XCTAssertFalse(NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary: package,
                progressUpdate: { notices.append($0) }, extractedDirectory: nil))
            XCTAssertFalse(NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary: package,
                progressUpdate: { notices.append($0) }, extractedDirectory: nil))
        }
        XCTAssertEqual(notices.count, 3) // guard returned before normal restore/backup progress
        XCTAssertEqual(book.title, "元の題名")
        XCTAssertEqual(bulk.storyListAsset?.filePath, assetURL)
        XCTAssertEqual(try Data(contentsOf: assetURL), bytes)
        try authority.validateWrite(head)
        let aliasAttempt: [String: Any] = ["people": [[
            "id": protected.id, "novelID": unrelated, "name": "別本を装った上書き", "speakerID": "",
            "updatedDate": "2099-01-01T00:00:00Z"
        ]]]
        XCTAssertThrowsError(try managed.write { try ManualDialogueStore.restore(realm: managed, data: aliasAttempt) })
        XCTAssertEqual(protected.name, "確定済み")
        // An explicitly selected unrelated book is still handled normally.
        try managed.write { try ManualDialogueStore.restore(realm: managed, data: ordinaryBackup) }
        let selected = try ManualDialogueStore.export(realm: managed, novelIDs: [unrelated])
        XCTAssertEqual((selected["people"] as? [[String: Any]])?.first?["name"] as? String, "他の本")
        XCTAssertEqual(managed.objects(RealmManualDialoguePerson.self).count, 2)
        // Even in a deliberately damaged fixture where the enrollment
        // marker is missing, a managed clear must not be silently exported.
        let quote = try XCTUnwrap(ManualDialogueDetector.candidates(text, rule: .japanese).first?.range)
        let candidate = try Boundary.CurrentAssignment.Store(realm: managed, source: managed, projectsEffectiveRows: true)
        _ = try candidate.edit(.init(page: head.page, location: quote.location, length: quote.length),
            .clear, writer: UUID(), head: head)
        try managed.write {
            managed.delete(managed.objects(AIReviewBodyAuthorityRecord.self).filter("id BEGINSWITH %@", "authored-managed-v1:"))
        }
        XCTAssertTrue(managed.objects(RealmManualDialogueAssignment.self).isEmpty)
        XCTAssertThrowsError(try ManualDialogueStore.export(realm: managed, novelIDs: [novel]))
        XCTAssertNoThrow(try ManualDialogueStore.export(realm: managed, novelIDs: [unrelated]))

    }

    @MainActor func testIsolatedBookEditorStagesImmutableBodyAndAtomicallyPublishesHead() throws {
        enum Abort: Error { case intentional }
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias Enrollment = AIAnalysisRealmStore.IsolatedAuthoredEnrollment
        let base = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let types = base.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } + [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let fixture = try IsolatedCurrentStateFixture(objectTypes: types)
        let db = try fixture.open()
        let novel = "synthetic-editor-asset-" + UUID().uuidString
        let a = "前。「おはよう」", b = "後。「おはよう」", adjacent = "「隣」"
        let rule = DialogueDetectionRule.japanese.rawValue
        func story(_ chapter: Int, _ body: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: body, novelID: novel, chapterNumber: chapter, downloadDate: Date())
        }
        func proof(_ chapter: Int, _ body: String) -> Boundary.PageProof {
            .init(novelID: novel, chapter: chapter, contentHash: ManualDialogueDetector.hash(body), ruleIdentity: rule)
        }
        let cached = RealmStoryBulk.storyCache
        defer { RealmStoryBulk.storyCache = cached }
        let oldBytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode([story(1, a), story(2, adjacent)])))
        let oldAsset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "editor-prior", data: oldBytes))
        let oldURL = oldAsset.filePath
        var committedURL: URL?
        defer {
            try? FileManager.default.removeItem(at: oldURL)
            if let committedURL { try? FileManager.default.removeItem(at: committedURL) }
        }
        let bulk = RealmStoryBulk()
        let id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1)
        bulk.id = id; bulk.novelID = novel; bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: id)
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule
            db.add(book)
            let p = RealmManualDialoguePerson(); p.id = "author-person"; p.novelID = novel; p.name = "著者側の話者"
            db.add(p)
            book.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel, chapterNumber: 2)
            bulk.storyListAsset = oldAsset; db.add(bulk)
        }
        let old = Authority.Head(page: proof(1, a), version: 1, token: UUID())
        let neighbor = Authority.Head(page: proof(2, adjacent), version: 1, token: UUID())
        let authority = try Authority(realm: db, authorizedHead: old)
        let nearby = try Authority(realm: db, authorizedHead: neighbor)
        XCTAssertThrowsError(try Enrollment.requireActive(db, page: old.page)) // Explicit default off.
        let book = try XCTUnwrap(RealmNovel.SearchNovelWith(realm: db, novelID: novel))
        try db.write { book.type = .URL }
        XCTAssertThrowsError(try Enrollment.enroll(authority, head: old)) // Not an authored book.
        try db.write { book.type = .UserCreated }
        try Enrollment.enroll(authority, head: old)
        XCTAssertThrowsError(try Enrollment.enroll(authority, head: old))
        let quote = try XCTUnwrap(ManualDialogueDetector.candidates(a, rule: .japanese).first?.range)
        try db.write {
            try ManualDialogueStore.setDialogueRanges(realm: db, novelID: novel, chapter: 1, hash: old.page.contentHash,
                ranges: [quote], kind: "person", personID: "author-person", speakerID: "")
        }
        let originalAssignment = try XCTUnwrap(db.objects(RealmManualDialogueAssignment.self).first)
        XCTAssertTrue(originalAssignment.aiReviewOrigin.hasPrefix("current-state:"))
        XCTAssertEqual(ManualDialogueSettings.load(realm: db, novelID: novel, cache: .init()).byPage[1]?.first?.personID, "author-person")
        let dialogue = try XCTUnwrap(ManualDialogueViewController.makeIsolatedPreview(realm: db, novelID: novel))
        dialogue.loadViewIfNeeded()
        XCTAssertTrue(dialogue.isolatedPreviewSpokenLabels.contains { $0.contains("著者側の話者") })
        RealmStoryBulk.storyCache = story(1, a)
        let editor = EditBookViewController(), staleEditor = EditBookViewController()
        let text = SZTextView(), staleText = SZTextView()
        text.text = b; staleText.text = "別の編集。"
        for (controller, field) in [(editor, text), (staleEditor, staleText)] {
            controller.currentStoryID = RealmStoryBulk.CreateUniqueID(novelID: novel, chapterNumber: 1)
            controller.storyTextView = field
        }
        var abort = true, abortedURL: URL?, stages = 0, result: Result<Authority.Head, Error>?
        editor.configureIsolatedStorySave(authority: authority, head: old, requireEnrollment: true, beforeCommit: { stagedURL in
            stages += 1
            XCTAssertNotEqual(stagedURL, oldURL)
            XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
            XCTAssertEqual(RealmStoryBulk.storyCache?.content, a)
            if abort { abortedURL = stagedURL; throw Abort.intentional }
            committedURL = stagedURL
        }, completed: { result = $0 })
        staleEditor.configureIsolatedStorySave(authority: authority, head: old, requireEnrollment: true, beforeCommit: { _ in
            XCTFail("stale writer reached pointer mutation")
        }, completed: { result = $0 })

        editor.saveCurrentStory()
        XCTAssertThrowsError(try XCTUnwrap(result).get()) { XCTAssertTrue($0 is Abort) }
        XCTAssertEqual(bulk.storyListAsset?.filePath, oldURL)
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(abortedURL).path))
        XCTAssertEqual(RealmStoryBulk.storyCache?.content, a)
        try authority.validateWrite(old)

        abort = false
        editor.saveCurrentStory()
        let new = try XCTUnwrap(result).get()
        XCTAssertEqual(new.page, proof(1, b))
        XCTAssertEqual(new.version, 2)
        XCTAssertNotEqual(new.token, old.token)
        XCTAssertNil(RealmStoryBulk.storyCache)
        XCTAssertEqual(bulk.storyListAsset?.filePath, committedURL)
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        let committed = try XCTUnwrap(committedURL)
        let newBytes = try Data(contentsOf: committed)
        try authority.validateWrite(new)
        try nearby.validateWrite(neighbor)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 2)?.content, adjacent)

        staleEditor.saveCurrentStory()
        XCTAssertThrowsError(try XCTUnwrap(result).get()) { XCTAssertEqual($0 as? Authority.Failure, .stale) }
        XCTAssertEqual(stages, 2)
        XCTAssertEqual(bulk.storyListAsset?.filePath, committed)
        XCTAssertEqual(try Data(contentsOf: committed), newBytes)
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)

        // The same shared setter and clear operate under B, not through a
        // separate review table or a second visible assignment source.
        try db.write {
            try ManualDialogueStore.setDialogueRanges(realm: db, novelID: novel, chapter: 1, hash: new.page.contentHash,
                ranges: [quote], kind: "normal", personID: "", speakerID: "")
        }
        XCTAssertEqual(ManualDialogueSettings.load(realm: db, novelID: novel, cache: .init()).byPage[1]?.first?.kind, "normal")
        try db.write {
            try ManualDialogueStore.clearDialogueRanges(realm: db, novelID: novel, chapter: 1, hash: new.page.contentHash, ranges: [quote])
        }
        XCTAssertNil(ManualDialogueSettings.load(realm: db, novelID: novel, cache: .init()).byPage[1])
        try Enrollment.pause(db, novel: novel, chapter: 1)
        text.text = a
        editor.saveCurrentStory()
        XCTAssertThrowsError(try XCTUnwrap(result).get())
        try authority.validateWrite(new)
        XCTAssertThrowsError(try db.write {
            try ManualDialogueStore.setDialogueRanges(realm: db, novelID: novel, chapter: 1, hash: new.page.contentHash,
                ranges: [quote], kind: "normal", personID: "", speakerID: "")
        })
        XCTAssertFalse(originalAssignment.isInvalidated)
        XCTAssertNil(ManualDialogueSettings.load(realm: try fixture.open(), novelID: novel, cache: .init()).byPage[1])
        dialogue.refreshIsolatedPreview()
        XCTAssertFalse(dialogue.isolatedPreviewSpokenLabels.contains { $0.contains("著者側の話者") })
        // A raw restored old assignment has no managed provenance, so even
        // if its body text is identical the enrolled/paused reader ignores it.
        try db.write {
            let restored = RealmManualDialogueAssignment()
            restored.novelID = novel; restored.chapterNumber = 1; restored.contentHash = old.page.contentHash
            restored.location = quote.location; restored.length = quote.length; restored.kind = "person"; restored.personID = "author-person"
            db.add(restored); bulk.storyListAsset = oldAsset
        }
        XCTAssertNil(ManualDialogueSettings.load(realm: db, novelID: novel, cache: .init()).byPage[1])
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 2)
    }

    @MainActor func testPersistentCurrentStateLifecycleReopensWithoutReplayingStaleResults() throws {
        typealias Flow = AIAnalysisRealmStore.IsolatedCurrentPhase
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias State = Boundary.CurrentAssignment
        let base = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let types = base.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
            [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let sender = try IsolatedCurrentStateFixture(objectTypes: types)
        let receiver = try IsolatedCurrentStateFixture(objectTypes: types)
        let novel = "synthetic-persistent-current-" + UUID().uuidString
        let a = "前。「おはよう」", b = "後。「おはよう」", adjacent = "「隣」"
        let rule = DialogueDetectionRule.japanese
        func page(_ chapter: Int, _ text: String) -> Boundary.PageProof {
            .init(novelID: novel, chapter: chapter, contentHash: ManualDialogueDetector.hash(text), ruleIdentity: rule.rawValue)
        }
        func story(_ chapter: Int, _ text: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: chapter, downloadDate: Date())
        }
        // IceCream's ordinary helper derives one mutable asset filename
        // from the bulk ID. Replicas on this simulator must not share it.
        var syntheticAssets: [URL] = []
        defer { for url in syntheticAssets { try? FileManager.default.removeItem(at: url) } }
        func persistBodies(_ db: Realm, firstBody: String) throws {
            let id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1)
            let bulk: RealmStoryBulk
            if let existing = db.object(ofType: RealmStoryBulk.self, forPrimaryKey: id) {
                bulk = existing
            } else {
                bulk = RealmStoryBulk()
                bulk.id = id; bulk.novelID = novel; bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: id)
            }
            let bytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode([story(1, firstBody), story(2, adjacent)])))
            let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "fixture-current-state", data: bytes))
            syntheticAssets.append(asset.filePath)
            bulk.storyListAsset = asset
            db.add(bulk, update: .modified)
        }
        func slot(_ p: Boundary.PageProof, _ body: String) throws -> State.Slot {
            let range = try XCTUnwrap(ManualDialogueDetector.candidates(body, rule: rule).first?.range)
            return .init(page: p, location: range.location, length: range.length)
        }
        let first = Authority.Head(page: page(1, a), version: 1, token: UUID())
        let second = Authority.Head(page: page(2, adjacent), version: 1, token: UUID())
        let firstSlot = try slot(first.page, a), secondSlot = try slot(second.page, adjacent)
        let writer = UUID(), person = UUID(), hand = UUID(), earlierAttempt = UUID(), laterAttempt = UUID()
        let born = Flow.Birth(id: person, name: "太郎", aliases: [])
        let birthEnvelope = try Flow.Envelope(version: 1, head: first, phase: .people, attempt: earlierAttempt, result: .people,
            births: [born], references: [], replacingRejected: nil).encoded()
        let refsEnvelope = try Flow.Envelope(version: 1, head: second, phase: .people, attempt: laterAttempt, result: .people,
            births: [], references: [person, hand], replacingRejected: nil).encoded()

        func initialize(_ fixture: IsolatedCurrentStateFixture) throws {
            try autoreleasepool {
                let db = try fixture.open()
                XCTAssertNil(db.configuration.inMemoryIdentifier)
                XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(db.configuration.fileURL?.path)))
                try db.write {
                    let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
                    db.add(book)
                    let row = RealmManualDialoguePerson(); row.id = hand.uuidString; row.novelID = novel; row.name = "確定した名前"
                    db.add(row)
                    try persistBodies(db, firstBody: a)
                }
                _ = try Authority(realm: db, authorizedHead: first)
                _ = try Authority(realm: db, authorizedHead: second)
            }
        }
        try initialize(sender)
        try initialize(receiver)

        let packets: (State.State, State.State) = try autoreleasepool {
            let db = try sender.open()
            let flow = try Flow(realm: db)
            try flow.materialize(birthEnvelope)
            let store = try State.Store(realm: db, source: db, projectsEffectiveRows: true)
            let draft = try store.edit(firstSlot, .propose(UUID(), .person(person.uuidString)), writer: writer, head: first)
            let neighbor = try store.edit(secondSlot, .set(.person(hand.uuidString)), writer: writer, head: second)
            return (draft, neighbor)
        }
        try autoreleasepool {
            let db = try receiver.open()
            let flow = try Flow(realm: db)
            XCTAssertThrowsError(try flow.materialize(refsEnvelope)) { XCTAssertEqual($0 as? Flow.Failure, .missingReference(person)) }
            XCTAssertTrue(db.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
            let store = try State.Store(realm: db, source: db, projectsEffectiveRows: true)
            XCTAssertThrowsError(try store.merge(packets.0, head: first))
            XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
            XCTAssertTrue(db.objects(AIReviewCurrentAssignmentRecord.self).isEmpty)
            try store.merge(packets.1, head: second)
        }
        let clear: State.State = try autoreleasepool {
            let db = try receiver.open()
            let flow = try Flow(realm: db)
            let store = try State.Store(realm: db, source: db, projectsEffectiveRows: true)
            XCTAssertNil(try flow.currentAttempt(second.page, .people, head: second))
            XCTAssertEqual(try store.get(secondSlot, head: second), packets.1)
            XCTAssertNil(try store.get(firstSlot, head: first))
            try flow.materialize(birthEnvelope)
            try flow.materialize(refsEnvelope)
            try store.merge(packets.0, head: first)
            XCTAssertEqual(try store.get(firstSlot, head: first), packets.0)
            let ordinary = try XCTUnwrap(db.objects(RealmManualDialogueAssignment.self).first(where: { $0.chapterNumber == 1 }))
            XCTAssertEqual(ordinary.personID, person.uuidString)
            XCTAssertTrue(store.includesEffectiveRow(ordinary))
            let metadata = try XCTUnwrap(db.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: firstSlot.key))
            XCTAssertFalse(String(decoding: metadata.payload, as: UTF8.self).contains(person.uuidString))
            db.beginWrite()
            ordinary.personID = hand.uuidString
            db.cancelWrite()
            XCTAssertEqual(ordinary.personID, person.uuidString)
            return try store.edit(firstSlot, .clear, writer: writer, head: first)
        }
        let newHead: Authority.Head = try autoreleasepool {
            let db = try receiver.open()
            let flow = try Flow(realm: db)
            let store = try State.Store(realm: db, source: db, projectsEffectiveRows: true)
            XCTAssertEqual(try store.get(firstSlot, head: first), clear)
            XCTAssertEqual(try store.merge(packets.0, head: first), clear)
            XCTAssertEqual(try flow.currentAttempt(first.page, .people, head: first), earlierAttempt)
            XCTAssertEqual(try flow.currentAttempt(second.page, .people, head: second), laterAttempt)
            XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1").isEmpty)
            let authority = try Authority(realm: db, authorizedHead: first)
            do {
                db.beginWrite()
                defer { db.cancelWrite() }
                try persistBodies(db, firstBody: b)
            }
            XCTAssertEqual(DialogueRuleStore.persistedStory(realm: db, novelID: novel, chapter: 1)?.content, a)
            try db.write { try persistBodies(db, firstBody: b) }
            let other = try sender.open()
            XCTAssertEqual(DialogueRuleStore.persistedStory(realm: other, novelID: novel, chapter: 1)?.content, a)
            let newer = try authority.recordExplicitReplacement(expected: first, replacement: page(1, b)).replacement
            try db.write { try persistBodies(db, firstBody: a) }
            return try authority.recordExplicitReplacement(expected: newer, replacement: first.page).replacement
        }
        try autoreleasepool {
            let db = try receiver.open()
            let flow = try Flow(realm: db)
            let store = try State.Store(realm: db, source: db, projectsEffectiveRows: true)
            XCTAssertThrowsError(try Authority(realm: db, authorizedHead: first))
            XCTAssertNil(try flow.currentAttempt(newHead.page, .people, head: newHead))
            XCTAssertThrowsError(try flow.materialize(birthEnvelope))
            XCTAssertThrowsError(try store.merge(packets.0, head: first))
            XCTAssertNil(try store.get(firstSlot, head: newHead))
            XCTAssertEqual(try store.get(secondSlot, head: second), packets.1)
            XCTAssertEqual(try flow.currentAttempt(second.page, .people, head: second), laterAttempt)
            let confirmed = try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: hand.uuidString))
            XCTAssertEqual(confirmed.name, "確定した名前")
            XCTAssertEqual(confirmed.aiReviewState, "")
            XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).count, 1)
        }
    }

    @MainActor func testIntegratedCurrentPhasesAcrossFileBackedPeersHoldBeforeAckAndPreserveHandEdits() throws {
        typealias Receiver = AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver
        typealias Flow = AIAnalysisRealmStore.IsolatedCurrentPhase
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        typealias State = Boundary.CurrentAssignment
        enum Interrupted: Error { case ack }
        let vanilla = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString))
        let types = vanilla.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
            [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
        let left = try IsolatedCurrentStateFixture(objectTypes: types), right = try IsolatedCurrentStateFixture(objectTypes: types)
        let novel = "synthetic-phase-wire-" + UUID().uuidString
        let bodies = ["はるが言った。「一」「二」", "なつが答えた。「三」", "「隣」"]
        let rule = DialogueDetectionRule.japanese
        let heads = bodies.enumerated().map { index, body in
            Authority.Head(page: .init(novelID: novel, chapter: index + 1, contentHash: ManualDialogueDetector.hash(body), ruleIdentity: rule.rawValue),
                           version: 1, token: UUID())
        }
        let person = UUID(), other = UUID(), hand = UUID(), writer = UUID()
        var cleanup: [URL] = []
        defer { for url in cleanup { try? FileManager.default.removeItem(at: url) } }
        func setup(_ fixture: IsolatedCurrentStateFixture) throws {
            let db = try fixture.open()
            let stories = bodies.enumerated().map { index, text in
                NovelSpeaker.Story(url: "", subtitle: "", content: text, novelID: novel, chapterNumber: index + 1, downloadDate: Date())
            }
            let bytes = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode(stories)))
            let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "phase-wire", data: bytes))
            cleanup.append(asset.filePath)
            let bulk = RealmStoryBulk(); bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1)
            bulk.novelID = novel; bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
            try db.write {
                bulk.storyListAsset = asset; db.add(bulk)
                let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated
                book.dialogueDetectionRuleRaw = rule.rawValue; db.add(book)
                let row = RealmManualDialoguePerson(); row.id = hand.uuidString; row.novelID = novel; row.name = "手動"
                db.add(row)
            }
            for head in heads {
                let authority = try Authority(realm: db, authorizedHead: head)
                try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority, head: head)
            }
        }
        try setup(left); try setup(right)
        func slots(_ index: Int) -> [State.Slot] {
            ManualDialogueDetector.candidates(bodies[index], rule: rule).map {
                .init(page: heads[index].page, location: $0.range.location, length: $0.range.length)
            }
        }
        func state(_ slot: State.Slot, revision: UInt64 = 1, personID: UUID? = nil) -> State.State {
            .init(slot: slot, stamp: .init(revision: revision, writer: writer),
                  value: .candidate(id: UUID(), speaker: .person((personID ?? person).uuidString), rejected: false),
                  generation: heads[slot.page.chapter - 1].token)
        }
        func people(_ index: Int, _ id: UUID, _ name: String) throws -> Data {
            try Flow.Envelope(version: 1, head: heads[index], phase: .people, attempt: UUID(),
                result: .people, births: [.init(id: id, name: name, aliases: [])], references: [], replacingRejected: nil).encoded()
        }
        let firstPeople = try people(0, person, "はる"), secondPeople = try people(1, other, "なつ")
        let p1 = try Receiver.Dialogue(attempt: UUID(), result: .assignments, proposals: slots(0).map { state($0) },
                                      replacingRejected: nil).bytes(head: heads[0])
        let p2 = try Receiver.Dialogue(attempt: UUID(), result: .assignments, proposals: [state(slots(1)[0])],
                                      replacingRejected: nil).bytes(head: heads[1])
        func packet(_ index: Int, people: Data?, dialogue: Data?, choice: Receiver.Decision = .pending) throws -> Data {
            try Receiver.Envelope(version: 1, head: heads[index], people: people,
                peopleDecision: people == nil ? nil : choice, dialogue: dialogue, dialogueDecision: dialogue == nil ? nil : choice).encoded()
        }
        let first = try packet(0, people: firstPeople, dialogue: p1)
        let second = try packet(1, people: secondPeople, dialogue: p2)
        var acks: [String] = []
        func deliver(_ data: Data, to realm: Realm, failAck: Bool = false) throws {
            try Receiver(realm: realm).receive({data}, acknowledge: {
                if failAck { throw Interrupted.ack }
                acks.append($0)
            })
        }
        let firstRange = NSRange(location: slots(0)[0].location, length: slots(0)[0].length)
        let receiver = try right.open()
        try receiver.write {
            try ManualDialogueStore.setDialogueRanges(realm: receiver, novelID: novel, chapter: 1, hash: heads[0].page.contentHash,
                ranges: [firstRange], kind: "person", personID: hand.uuidString, speakerID: "")
        }
        XCTAssertThrowsError(try deliver(second, to: receiver)) { XCTAssertEqual($0 as? Flow.Failure, .missingReference(person)) }
        XCTAssertTrue(acks.isEmpty)
        XCTAssertTrue(receiver.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        XCTAssertNil(receiver.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: other.uuidString))
        XCTAssertEqual(receiver.objects(RealmManualDialogueAssignment.self).count, 1)
        XCTAssertThrowsError(try deliver(first, to: receiver, failAck: true)) { XCTAssertTrue($0 is Interrupted) }
        XCTAssertEqual(receiver.objects(RealmManualDialogueAIPhaseReceipt.self).count, 2)
        XCTAssertTrue(acks.isEmpty)
        let continued = try right.open()
        try deliver(first, to: continued)
        XCTAssertEqual(acks.count, 1)
        try deliver(second, to: continued)
        XCTAssertEqual(acks.count, 2)
        let source = try left.open()
        try deliver(first, to: source); try deliver(second, to: source)
        // Candidate phase references are identical, but local assignment
        // members differ because one peer already had a hand choice.
        XCTAssertEqual(source.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1 AND aiReviewState = 'pending'").count, 2)
        XCTAssertEqual(continued.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1 AND aiReviewState = 'pending'").count, 1)
        let spoken = ManualDialogueSettings.load(realm: continued, novelID: novel, cache: .init())
        XCTAssertEqual(spoken.byPage[1]?.first(where: { $0.range == firstRange })?.personID, hand.uuidString)
        XCTAssertEqual(spoken.byPage[2]?.first?.personID, person.uuidString)
        let confirmation = try packet(0, people: firstPeople, dialogue: p1, choice: .confirmed)
        try deliver(confirmation, to: source); try deliver(confirmation, to: continued)
        try deliver(first, to: continued) // no rollback to pending
        XCTAssertEqual(continued.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 1 AND aiReviewState = ''").count, 2)
        XCTAssertEqual(continued.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: person.uuidString)?.aiReviewState, "")
        let secondRange = NSRange(location: slots(1)[0].location, length: slots(1)[0].length)
        try continued.write {
            try ManualDialogueStore.clearDialogueRanges(realm: continued, novelID: novel, chapter: 2,
                hash: heads[1].page.contentHash, ranges: [secondRange])
        }
        let rejection = try packet(1, people: secondPeople, dialogue: p2, choice: .rejected)
        try deliver(rejection, to: source); try deliver(rejection, to: continued)
        let rejectedCurrent = try Receiver(realm: source).outboundCurrentDialogue(head: heads[1])
        let rejectedDTO = try Receiver.CurrentDialogueCohort.decode(rejectedCurrent)
        XCTAssertEqual(rejectedDTO.result, .assignments)
        XCTAssertEqual(rejectedDTO.decision, .rejected)
        guard case .rejection(_, let fingerprint)? = rejectedDTO.currentSlots.first?.value else {
            return XCTFail("expected exact candidate rejection marker")
        }
        XCTAssertEqual(fingerprint, rejectedDTO.receiptMembers.first?.fingerprint)
        XCTAssertFalse(String(decoding: rejectedCurrent, as: UTF8.self).contains(person.uuidString))
        try deliver(rejectedCurrent, to: continued)
        try deliver(second, to: continued) // no resurrection
        XCTAssertNil(ManualDialogueSettings.load(realm: continued, novelID: novel, cache: .init()).byPage[2])
        XCTAssertEqual(continued.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: other.uuidString)?.aiReviewState, "rejected")
        let competingConfirmation = try packet(1, people: secondPeople, dialogue: p2, choice: .confirmed)
        let beforeConflict = acks.count
        XCTAssertThrowsError(try deliver(competingConfirmation, to: continued))
        XCTAssertEqual(acks.count, beforeConflict)
        let zeroID = UUID()
        let zero = try Receiver.Dialogue(attempt: zeroID, result: .zero, proposals: [], replacingRejected: nil).bytes(head: heads[2])
        try deliver(packet(2, people: nil, dialogue: zero), to: continued)
        let proof = try Flow(realm: continued).currentAttempt(heads[2].page, .dialogue, head: heads[2])
        XCTAssertEqual(proof, zeroID)
        XCTAssertTrue(continued.objects(RealmManualDialogueAssignment.self).filter("chapterNumber = 3").isEmpty)
        XCTAssertEqual(DialogueRuleStore.persistedStory(realm: continued, novelID: novel, chapter: 3)?.content, bodies[2])
    }

    @MainActor func testCurrentPhaseEnvelopeDefersAtomicTwoPageMaterializationAndFencesABA() throws {
        typealias Flow = AIAnalysisRealmStore.IsolatedCurrentPhase
        typealias Authority = AIAnalysisRealmStore.IsolatedBodyRetirement
        let schemaSource = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let types = schemaSource.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type }
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion,
                                                objectTypes: types + [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]))
        let novel = "synthetic-envelope-" + UUID().uuidString
        let rule = DialogueDetectionRule.japanese.rawValue
        let a = "太郎と言った。「おはよう」", b = "太郎が言った。「おはよう」"
        func page(_ n: Int, _ body: String = a) -> Boundary.PageProof {
            .init(novelID: novel, chapter: n, contentHash: ManualDialogueDetector.hash(body), ruleIdentity: rule)
        }
        func story(_ n: Int, _ body: String) -> NovelSpeaker.Story {
            .init(url: "", subtitle: "", content: body, novelID: novel, chapterNumber: n, downloadDate: Date())
        }
        let p1 = Authority.Head(page: page(1), version: 1, token: UUID())
        let p2 = Authority.Head(page: page(2), version: 1, token: UUID())
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule
            db.add(book)
            RealmStoryBulk.SetStoryWith(realm: db, story: story(1, a))
            RealmStoryBulk.SetStoryWith(realm: db, story: story(2, a))
        }
        let authority = try Authority(realm: db, authorizedHead: p1)
        _ = try Authority(realm: db, authorizedHead: p2)
        let flow = try Flow(realm: db)
        let one = UUID(), two = UUID(), birthID = UUID(), dependentID = UUID(), manualID = UUID()
        func envelope(_ head: Authority.Head, _ attempt: UUID, _ mode: AIAnalysisMode = .people,
                      births: [Flow.Birth] = [], refs: [UUID] = [], replacing: UUID? = nil) -> Flow.Envelope {
            .init(version: 1, head: head, phase: mode, attempt: attempt,
                  result: births.isEmpty && refs.isEmpty ? .zero : .people, births: births, references: refs, replacingRejected: replacing)
        }
        let linkedID = UUID(), unlinkedID = UUID()
        let linked = Flow.Birth(id: linkedID, name: "候補側から参照", aliases: [])
        let unlinked = Flow.Birth(id: unlinkedID, name: "参照なし", aliases: [])
        let born = Flow.Birth(id: birthID, name: "太郎", aliases: ["太郎君"])
        let dependent = Flow.Birth(id: dependentID, name: "次郎", aliases: [])
        let source = envelope(p1, one, births: [born, linked, unlinked])
        let destination = try envelope(p2, two, births: [dependent], refs: [birthID, manualID]).encoded()
        XCTAssertThrowsError(try flow.materialize(destination)) {
            XCTAssertTrue($0 as? Flow.Failure == .missingReference(birthID) || $0 as? Flow.Failure == .missingReference(manualID))
        }
        XCTAssertNil(try flow.currentAttempt(p2.page, .people, head: p2))
        XCTAssertTrue(db.objects(RealmManualDialogueAIPhaseReceipt.self).isEmpty)
        XCTAssertTrue(db.objects(RealmManualDialoguePerson.self).isEmpty)
        XCTAssertThrowsError(try Flow.Envelope.decode(Data(repeating: 32, count: Flow.Envelope.limit + 1)))
        XCTAssertThrowsError(try envelope(p2, two, births: [dependent], refs: [dependentID]).encoded())
        let data = try source.encoded()
        XCTAssertThrowsError(try Flow.Envelope.decode(data + Data([32])))
        try flow.materialize(data)
        try db.write {
            let hand = RealmManualDialoguePerson(); hand.id = manualID.uuidString; hand.novelID = novel; hand.name = "手入力"
            db.add(hand)
        }
        let reopened = try Flow(realm: Realm(configuration: db.configuration))
        try reopened.materialize(destination)
        XCTAssertEqual(try reopened.currentAttempt(p2.page, .people, head: p2), two)
        let quote = try XCTUnwrap(ManualDialogueDetector.candidates(a, rule: .japanese).first?.range)
        let assignments = try Boundary.CurrentAssignment.Store(realm: db, source: db)
        let slot = Boundary.CurrentAssignment.Slot(page: p2.page, location: quote.location, length: quote.length)
        try assignments.edit(slot, .set(.person(linkedID.uuidString)), writer: UUID(), head: p2)
        XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
        let changed = envelope(p1, one, births: [.init(id: birthID, name: "別人", aliases: []), linked, unlinked])
        XCTAssertThrowsError(try reopened.materialize(changed.encoded()))
        try reopened.settle(p1.page, .people, attempt: one, accept: false, head: p1)
        try reopened.materialize(data)
        let replacement = UUID()
        try reopened.materialize(envelope(p1, replacement, replacing: one).encoded())
        XCTAssertThrowsError(try reopened.settle(p1.page, .people, attempt: one, accept: false, head: p1))
        XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: birthID.uuidString)?.aiReviewState, "pending")
        XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: linkedID.uuidString)?.aiReviewState, "pending")
        XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: unlinkedID.uuidString)?.aiReviewState, "rejected")
        XCTAssertEqual(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: manualID.uuidString)?.name, "手入力")
        XCTAssertEqual(try reopened.currentAttempt(p1.page, .people, head: p1), replacement)
        try db.write { RealmStoryBulk.SetStoryWith(realm: db, story: story(1, b)) }
        let headB = try authority.recordExplicitReplacement(expected: p1, replacement: page(1, b)).replacement
        try db.write { RealmStoryBulk.SetStoryWith(realm: db, story: story(1, a)) }
        let headA2 = try authority.recordExplicitReplacement(expected: headB, replacement: page(1)).replacement
        XCTAssertNil(try reopened.currentAttempt(headA2.page, .people, head: headA2))
        XCTAssertThrowsError(try reopened.materialize(data))
        XCTAssertThrowsError(try reopened.materialize(envelope(headA2, replacement).encoded()))
        let freshZero = UUID()
        try reopened.materialize(envelope(headA2, freshZero).encoded())
        XCTAssertEqual(try reopened.currentAttempt(headA2.page, .people, head: headA2), freshZero)
        XCTAssertEqual(try reopened.currentAttempt(p2.page, .people, head: p2), two)
    }

    @MainActor func testCurrentPersonAndPhaseReuseRealmRowsWithExactAttempt() throws {
        typealias Flow = AIAnalysisRealmStore.IsolatedCurrentPhase
        let db = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let novel = "synthetic-current-people-" + UUID().uuidString
        let rule = DialogueDetectionRule.japanese
        let body = "太郎と言った。「おはよう」"
        try db.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
            db.add(book)
            for chapter in 1...2 {
                RealmStoryBulk.SetStoryWith(realm: db, story: .init(url: "", subtitle: "", content: body, novelID: novel, chapterNumber: chapter, downloadDate: Date()))
            }
        }
        let flow = try Flow(realm: db)
        func page(_ n: Int, text: String = body) -> Boundary.PageProof {
            .init(novelID: novel, chapter: n, contentHash: ManualDialogueDetector.hash(text), ruleIdentity: rule.rawValue)
        }
        func person(_ id: UUID) throws -> RealmManualDialoguePerson {
            try XCTUnwrap(db.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id.uuidString))
        }
        func receipt(_ n: Int, _ mode: AIAnalysisMode) throws -> RealmManualDialogueAIPhaseReceipt {
            let key = AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: n,
                contentHash: page(n).contentHash, rule: rule.rawValue, mode: mode)
            return try XCTUnwrap(db.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: key))
        }
        let protected = UUID(), referenced = UUID(), disposable = UUID(), shared = UUID()
        let a = UUID(), zero = UUID(), retry = UUID()
        let births = [protected, referenced, disposable, shared].map { Flow.Birth(id: $0, name: "太郎", aliases: []) }
        XCTAssertThrowsError(try flow.complete(page(1, text: "次郎と言った。「おはよう」"), .people, attempt: a, births: births)) {
            XCTAssertEqual($0 as? Flow.Failure, .stale)
        }
        try flow.complete(page(1), .people, attempt: a, births: births)
        try flow.complete(page(2), .people, attempt: a, people: [shared])
        try flow.complete(page(1), .dialogue, attempt: zero)
        XCTAssertEqual(try receipt(1, .dialogue).personIDsJSON, "[]")
        XCTAssertEqual(try receipt(1, .dialogue).assignmentIDsJSON, "[]")
        let hand = try person(protected)
        try db.write {
            hand.aiReviewState = ""; hand.name = "手で確定した太郎"
            let row = RealmManualDialogueAssignment()
            row.novelID = novel; row.chapterNumber = 1; row.contentHash = page(1).contentHash
            row.kind = "person"; row.personID = referenced.uuidString
            db.add(row)
        }
        XCTAssertEqual(try person(referenced).name, try person(disposable).name)
        XCTAssertNotEqual(try person(referenced).id, try person(disposable).id)
        try flow.settle(page(1), .people, attempt: a, accept: false)
        XCTAssertEqual(hand.name, "手で確定した太郎")
        XCTAssertEqual(hand.aiReviewState, "")
        XCTAssertEqual(try person(referenced).aiReviewState, "pending")
        XCTAssertEqual(try person(shared).aiReviewState, "pending")
        try flow.settle(page(2), .people, attempt: a, accept: true)
        XCTAssertEqual(try person(shared).aiReviewState, "pending")
        XCTAssertEqual(try person(disposable).aiReviewState, "rejected")
        XCTAssertFalse(try person(disposable).isDeleted)
        try flow.complete(page(1), .people, attempt: a, births: births)
        XCTAssertEqual(try receipt(1, .people).disposition, "rejected")
        XCTAssertThrowsError(try flow.complete(page(1), .people, attempt: retry, replacingRejected: UUID()))
        let new = UUID()
        try flow.complete(page(1), .people, attempt: retry, births: [.init(id: new, name: "太郎", aliases: [])], replacingRejected: a)
        XCTAssertThrowsError(try flow.settle(page(1), .people, attempt: a, accept: false)) {
            XCTAssertEqual($0 as? Flow.Failure, .stale)
        }
        XCTAssertEqual(try person(new).aiReviewState, "pending")
        try flow.settle(page(1), .people, attempt: retry, accept: true)
        XCTAssertEqual(try person(new).aiReviewState, "")
        try flow.settle(page(1), .dialogue, attempt: zero, accept: true)
        XCTAssertEqual(try receipt(1, .dialogue).disposition, "confirmed")
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count, 3)
    }
    #endif

    #if targetEnvironment(simulator)
    @MainActor func testCurrentAssignmentStateConvergesWithoutJournalOrWallClock() throws {
        typealias Model = Boundary.CurrentAssignment
        let novel = "synthetic:本", original = "太郎は言った。😀「おはよう」", changed = "次郎は言った。😀「おはよう」"
        let rule = DialogueDetectionRule.japanese
        let proof = Boundary.PageProof(novelID: novel, chapter: 1, contentHash: ManualDialogueDetector.hash(original), ruleIdentity: rule.rawValue)
        let range = try XCTUnwrap(ManualDialogueDetector.candidates(original, rule: rule).first?.range)
        let slot = Model.Slot(page: proof, location: range.location, length: range.length)
        XCTAssertEqual(ManualDialogueDetector.candidates(changed, rule: rule).first?.range, range)
        XCTAssertTrue(slot.matches(body: original, rule: rule))
        XCTAssertFalse(slot.matches(body: changed, rule: rule))
        let archived = try JSONEncoder().encode(slot)
        XCTAssertEqual(try JSONDecoder().decode(Model.Slot.self, from: archived).key, slot.key)
        XCTAssertEqual(slot.key, "assignment-v1-214bd7546d0c0109797a421b99034b5bbfa32c4bec22a1c1ade42fd25e8710bb")
        var syntheticAssets: [URL] = []
        defer { for url in syntheticAssets { try? FileManager.default.removeItem(at: url) } }
        func replica(_ body: String) throws -> (Realm, Model.Store) {
            let source = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
            try source.write {
                let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
                source.add(book)
                let story = Story(url: "", subtitle: "", content: body, novelID: novel, chapterNumber: 1, downloadDate: Date())
                let bulk = RealmStoryBulk()
                bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novel, chapterNumber: 1)
                bulk.novelID = novel
                bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
                let blob = try XCTUnwrap(NiftyUtility.compress(data: JSONEncoder().encode([story])))
                let asset = try XCTUnwrap(CreamAsset.create(objectID: UUID().uuidString, propName: "synthetic-assignment-state", data: blob))
                syntheticAssets.append(asset.filePath)
                bulk.storyListAsset = asset
                source.add(bulk)
            }
            let state = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [AIReviewCurrentAssignmentRecord.self]))
            return (state, try Model.Store(realm: state, source: source))
        }
        let (leftRows, left) = try replica(original)
        let (rightRows, right) = try replica(original)
        let (_, staleBody) = try replica(changed)
        let w1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let w2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let proposal = UUID(), replacement = UUID()
        let first = try left.edit(slot, .propose(proposal, .person("P")), writer: w1)
        XCTAssertThrowsError(try staleBody.merge(first)) { XCTAssertEqual($0 as? Model.Failure, .wrongBody) }
        XCTAssertThrowsError(try staleBody.get(slot)) { XCTAssertEqual($0 as? Model.Failure, .wrongBody) }
        try right.merge(first)
        let rejected = try right.edit(slot, .reject(proposal, first.stamp), writer: w2)
        let next = try left.edit(slot, .propose(replacement, .voice("V")), writer: w1)
        XCTAssertEqual(try left.merge(rejected), next)
        XCTAssertEqual(try right.merge(next), next)
        XCTAssertEqual(try right.merge(first), next)
        XCTAssertEqual(try right.merge(next), next)
        XCTAssertThrowsError(try right.edit(slot, .reject(proposal, first.stamp), writer: w2)) { XCTAssertEqual($0 as? Model.Failure, .stale) }
        let saved = try left.edit(slot, .confirm(replacement, next.stamp, .person("Q")), writer: w1)
        let cleared = try right.edit(slot, .clear, writer: w2)
        XCTAssertEqual(saved.stamp.revision, cleared.stamp.revision)
        XCTAssertEqual(try left.merge(cleared), cleared)
        XCTAssertEqual(try right.merge(saved), cleared)
        XCTAssertEqual(try right.merge(next), cleared)
        XCTAssertThrowsError(try right.edit(slot, .propose(UUID(), .person("P")), writer: w2)) { XCTAssertEqual($0 as? Model.Failure, .stale) }
        XCTAssertEqual(leftRows.objects(AIReviewCurrentAssignmentRecord.self).count, 1)
        XCTAssertEqual(rightRows.objects(AIReviewCurrentAssignmentRecord.self).count, 1)

        // Compare-and-set fake checks race/retry without pretending this is
        // the maintained CloudKit adapter. Retry re-merges the latest state.
        var server = saved
        let observed = server
        server = cleared
        func compareAndSet(_ new: Model.State, expected: Model.State) -> Bool {
            guard server == expected else { return false }; server = new; return true
        }
        XCTAssertFalse(compareAndSet(saved, expected: observed))
        let latest = server
        let retry = try Model.State.join(latest, saved)
        XCTAssertTrue(compareAndSet(retry, expected: latest))
        XCTAssertEqual(server, cleared)
    }

    #endif
    @MainActor func testLabActivationDescriptorUsesExactChangeTagAndNeverRecreatesStaleDelete() async throws {
        typealias Adapter = Boundary.IsolatedLabActivationDescriptor
        typealias Pin = Boundary.IsolatedIncarnationPin
        final class Tagged: CKRecord, @unchecked Sendable {
            var tag = "server-1"
            override var recordChangeTag: String? { tag }
        }
        let container = "iCloud.com.limuraproducts.cloudkitoperationlab"
        let account = String(repeating: "a", count: 64)
        let scope = Boundary.LegacyRoutingPolicy.Session(container: container, environment: "Development", accountFingerprint: account, generation: UUID())
        var activeScope = scope
        let run = UUID()
        let control = CKRecordZone.ID(zoneName: "ManualDialogueAIReviewSmokeV1-Activation-" + run.uuidString, ownerName: CKCurrentUserDefaultName)
        let id = CKRecord.ID(recordName: "review-smoke-descriptor-v1", zoneID: control)
        let a = Pin(container: container, environment: "Development", account: account, incarnation: UUID())
        let b = Pin(container: container, environment: "Development", account: account, incarnation: UUID())
        let entitlements: [String: Any] = ["com.apple.developer.icloud-container-environment": "Development",
            "com.apple.developer.icloud-container-identifiers": [container], "com.apple.developer.icloud-services": ["CloudKit"]]
        func make(_ id: CKRecord.ID, _ purpose: String, _ tag: String) -> Tagged {
            let row = Tagged(recordType: "ManualDialogueAIReviewSmokeDeploymentV1", recordID: id)
            row.tag = tag; row["schemaVersion"] = NSNumber(value: 1)
            row["operationRecordType"] = "ManualDialogueAIReviewSmokeOperationV1"; row["purpose"] = purpose
            return row
        }
        func marker(_ pin: Pin, value: String? = nil) -> Tagged {
            make(.init(recordName: "review-smoke-ready-v1", zoneID: pin.physicalZone), value ?? "ready:" + pin.incarnation.uuidString, "marker")
        }
        var server: [CKRecord.ID: Tagged] = [:]
        var descriptorError: CKError.Code?
        var deleteBeforeSave = false, removeMarkerAfterSave = false
        var writes: [String?] = []
        var markerWrites: [CKRecord.ID] = []
        let adapter = try Adapter(scope: scope, run: run, entitlements: entitlements, activeSession: { activeScope },
            verifiedPrivateAccount: { account }, fetch: { key in
                if key == id, let descriptorError { throw CKError(descriptorError) }
                guard let row = server[key] else { throw CKError(.unknownItem) }
                return make(key, row["purpose"] as? String ?? "", row.tag)
            }, save: { row, policy in
                XCTAssertEqual(policy, .ifServerRecordUnchanged)
                if row.recordID != id {
                    XCTAssertEqual(row.recordID.recordName, "review-smoke-ready-v1")
                    XCTAssertNil(row.recordChangeTag)
                    markerWrites.append(row.recordID)
                    guard server[row.recordID] == nil else { return .failure(CKError(.serverRecordChanged)) }
                    let marked = make(row.recordID, row["purpose"] as? String ?? "", "marker-write")
                    server[row.recordID] = marked
                    return .success(marked)
                }
                writes.append(row.recordChangeTag)
                if deleteBeforeSave { server.removeValue(forKey: id); return .failure(CKError(.unknownItem)) }
                let next = make(id, row["purpose"] as? String ?? "", "server-" + String(writes.count))
                server[id] = next
                if removeMarkerAfterSave { server.removeValue(forKey: marker(b).recordID) }
                return .success(next)
            })
        let absent = try await adapter.observe()
        XCTAssertEqual(absent, .absent)
        descriptorError = .networkFailure
        do { _ = try await adapter.observe(); XCTFail("failure misclassified absent") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        descriptorError = .zoneNotFound
        do { _ = try await adapter.observe(); XCTFail("missing control zone accepted") }
        catch { XCTAssertEqual((error as? CKError)?.code, .zoneNotFound) }
        descriptorError = nil
        do { try await adapter.publish(a, replacing: .absent); XCTFail("missing target marker accepted") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .hold) }
        server[marker(a).recordID] = marker(a, value: "broken")
        do { try await adapter.publish(a, replacing: .absent); XCTFail("invalid marker accepted") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .malformed) }
        XCTAssertTrue(writes.isEmpty)
        server[marker(a).recordID] = marker(a)
        try await adapter.publish(a, replacing: .absent)
        XCTAssertEqual(writes, [nil])
        server.removeValue(forKey: marker(a).recordID)
        server[marker(b).recordID] = marker(b)
        let expected = try await adapter.observe()
        XCTAssertEqual(expected, .active(pin: a, revision: Data("server-1".utf8), ready: false))
        do { try await adapter.publish(b, replacing: .active(pin: a, revision: Data([7]), ready: false)); XCTFail("stale revision accepted") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .hold) }
        XCTAssertEqual(writes, [nil])
        deleteBeforeSave = true
        do { try await adapter.publish(b, replacing: expected); XCTFail("deleted descriptor recreated") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .hold) }
        XCTAssertEqual(writes, [nil, "server-1"])
        XCTAssertNil(server[id])
        deleteBeforeSave = false
        server[id] = make(id, "active:" + a.incarnation.uuidString, "another-revision")
        let later = try await adapter.observe()
        removeMarkerAfterSave = true
        do { try await adapter.publish(b, replacing: later); XCTFail("dangling marker claimed ready") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .hold) }
        XCTAssertEqual(writes, [nil, "server-1", "another-revision"])
        removeMarkerAfterSave = false
        let c = Pin(container: container, environment: "Development", account: account, incarnation: UUID())
        server[marker(c).recordID] = marker(c)
        let dangling = try await adapter.observe()
        try await adapter.publish(c, replacing: dangling)
        XCTAssertEqual(writes, [nil, "server-1", "another-revision", "server-3"])
        let replaced = try await adapter.observe()
        XCTAssertEqual(replaced, .active(pin: c, revision: Data("server-4".utf8), ready: true))
        activeScope = .init(container: container, environment: "Development", accountFingerprint: account, generation: UUID())
        do { _ = try await adapter.observe(); XCTFail("stale lease accepted") }
        catch { XCTAssertEqual(error as? Adapter.Failure, .scope) }

        #if targetEnvironment(simulator)
        final class Transfer: Boundary.IsolatedIncarnationTransport {
            var used: [CKRecordZone.ID] = []
            func verifyDeployment() async throws { XCTFail("legacy transfer") }
            func readCurrentPin() async throws -> Pin? { XCTFail("transfer must not route"); return nil }
            func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> { XCTFail("legacy send"); return [] }
            func receive(after cursor: Data?) async throws -> Boundary.TransportPage {
                XCTFail("legacy receive"); return .init(records: [], cursor: Data([1]), moreComing: false)
            }
            func send(_ records: [CKRecord], into zone: CKRecordZone.ID) async throws -> Set<CKRecord.ID> {
                XCTFail("fresh queue empty"); return []
            }
            func receive(from zone: CKRecordZone.ID, after cursor: Data?) async throws -> Boundary.TransportPage {
                used.append(zone); return .init(records: [], cursor: Data([5]), moreComing: false)
            }
        }
        let transfer = Transfer()
        activeScope = scope
        // Independent synthetic deployment starts before any publication.
        server.removeAll()
        var zones: Set<CKRecordZone.ID> = [a.physicalZone]
        var freshCreates = 0
        let backend = Boundary.IsolatedLabActivationBackend(descriptor: adapter, createExclusively: { zone in
            guard zones.insert(zone).inserted else { throw CKError(.serverRejectedRequest) }
            freshCreates += 1
            return zone
        }, transfer: transfer)
        do { try await backend.provisionFresh(a); XCTFail("existing physical zone accepted") }
        catch { XCTAssertEqual((error as? CKError)?.code, .serverRejectedRequest) }
        XCTAssertTrue(markerWrites.isEmpty)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let activation = Boundary.IsolatedIncarnationActivation(scope: scope, directory: root, backend: backend, lease: { activeScope == scope })
        let passive = try await activation.resume(nil)
        XCTAssertNil(passive)
        XCTAssertEqual(freshCreates, 0)
        let binding = try await activation.enableExplicitly(expected: .absent)
        XCTAssertEqual(freshCreates, 1)
        XCTAssertEqual(writes.count, 5)
        XCTAssertEqual(markerWrites.map(\.zoneID), [binding.pin.physicalZone])
        XCTAssertNotEqual(binding.pin, a)
        _ = try await binding.writer.synchronizeOnePage()
        XCTAssertEqual(transfer.used, [binding.pin.physicalZone])
        XCTAssertEqual(binding.journal.cursor, Data([5]))
        do { try await backend.provisionFresh(binding.pin); XCTFail("duplicate fresh create") }
        catch { XCTAssertEqual((error as? CKError)?.code, .serverRejectedRequest) }
        XCTAssertEqual(freshCreates, 1)
        XCTAssertEqual(markerWrites.count, 1)
        #endif
    }

    @MainActor func testExplicitIncarnationActivationDoesNotAdoptOrMoveOldQueue() async throws {
        typealias Activation = Boundary.IsolatedIncarnationActivation
        typealias Pin = Boundary.IsolatedIncarnationPin
        typealias Observation = Activation.Observation
        final class Stub: Activation.Backend {
            var current: Observation = .absent
            var observedError: CKError.Code?
            var onCreate: (() -> Void)?
            var losePublishResponse = false
            var created: [Pin] = [], published: [Pin] = []
            var readZones: [CKRecordZone.ID] = []
            func observe() async throws -> Observation {
                if let observedError { throw CKError(observedError) }
                return current
            }
            func provisionFresh(_ pin: Pin) async throws { created.append(pin); onCreate?() }
            func publish(_ pin: Pin, replacing expected: Observation) async throws {
                guard current == expected else { throw Activation.Failure.changed }
                published.append(pin)
                current = .active(pin: pin, revision: Data([UInt8(published.count)]), ready: true)
                if losePublishResponse { throw CKError(.networkFailure) }
            }
            func readCurrentPin() async throws -> Pin? {
                if case .active(let pin, _, true) = try await observe() { return pin }
                return nil
            }
            func verifyDeployment() async throws { XCTFail("unbound route") }
            func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> { XCTFail("unbound route"); return [] }
            func receive(after cursor: Data?) async throws -> Boundary.TransportPage {
                XCTFail("unbound route"); return .init(records: [], cursor: Data([1]), moreComing: false)
            }
            func send(_ records: [CKRecord], into zone: CKRecordZone.ID) async throws -> Set<CKRecord.ID> {
                XCTFail("old queue must not send"); return []
            }
            func receive(from zone: CKRecordZone.ID, after cursor: Data?) async throws -> Boundary.TransportPage {
                readZones.append(zone); return .init(records: [], cursor: Data([2]), moreComing: false)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = Boundary.LegacyRoutingPolicy.Session(container: "fixture", environment: "Development", accountFingerprint: "A", generation: UUID())
        let stub = Stub()
        func coordinator() -> Activation { .init(scope: scope, directory: root, backend: stub, lease: { true }) }
        let flow = coordinator()
        let passive = try await flow.resume(nil)
        XCTAssertNil(passive)
        stub.observedError = .networkFailure
        do { _ = try await flow.enableExplicitly(expected: .absent); XCTFail("timeout is not absence") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        XCTAssertTrue(stub.created.isEmpty)
        stub.observedError = nil
        let a = try await flow.enableExplicitly(expected: .absent)
        let old = Boundary.Operation(id: UUID(), body: .reject(proposalID: UUID()))
        try a.journal.enqueue([old])
        try a.journal.receive([], from: nil, advancingTo: Data([8]))
        let resumed = try await coordinator().resume(a.pin)
        XCTAssertEqual(resumed?.pin, a.pin)

        let stale: Observation = .active(pin: a.pin, revision: Data([9]), ready: false)
        let actionable: Observation = .active(pin: a.pin, revision: Data([10]), ready: false)
        stub.current = actionable
        do { _ = try await flow.enableExplicitly(expected: stale, replacing: a.pin); XCTFail("stale consent") }
        catch { XCTAssertEqual(error as? Activation.Failure, .changed) }
        XCTAssertEqual(stub.created, [a.pin])
        stub.onCreate = { stub.current = stale }
        do { _ = try await flow.enableExplicitly(expected: actionable, replacing: a.pin); XCTFail("lost publication race") }
        catch { XCTAssertEqual(error as? Activation.Failure, .changed) }
        XCTAssertEqual(stub.published, [a.pin])
        XCTAssertEqual(stub.created.count, 2)
        stub.onCreate = nil

        // Positive publication with a lost response must not turn passive cold
        // startup into an implicit consent or move the old pending operation.
        stub.losePublishResponse = true
        do { _ = try await flow.enableExplicitly(expected: stale, replacing: a.pin); XCTFail("unknown publication result") }
        catch { XCTAssertEqual((error as? CKError)?.code, .networkFailure) }
        let unknown = try XCTUnwrap(stub.published.last)
        let cold = coordinator()
        let nothing = try await cold.resume(nil)
        XCTAssertNil(nothing)
        do { _ = try await cold.resume(unknown); XCTFail("unbound published incarnation adopted") }
        catch { XCTAssertEqual(error as? Activation.Failure, .unavailable) }
        let successfulPublication = stub.current
        stub.current = .absent
        do { _ = try await cold.recoverApprovedPublication(); XCTFail("missing target recovered") }
        catch { XCTAssertEqual(error as? Activation.Failure, .changed) }
        stub.current = .active(pin: a.pin, revision: Data([11]), ready: true)
        do { _ = try await cold.recoverApprovedPublication(); XCTFail("different target recovered") }
        catch { XCTAssertEqual(error as? Activation.Failure, .changed) }
        stub.current = successfulPublication
        let intentURL = try scope.journalURL(in: root).appendingPathExtension("activation-intent")
        let originalIntent = try Data(contentsOf: intentURL)
        try Data("unreadable".utf8).write(to: intentURL, options: .atomic)
        do { _ = try await cold.recoverApprovedPublication(); XCTFail("unreadable intent accepted") }
        catch { XCTAssertTrue(error is DecodingError) }
        var expiredIntent = try XCTUnwrap(JSONSerialization.jsonObject(with: originalIntent) as? [String: Any])
        expiredIntent["created"] = Date().addingTimeInterval(-601).timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: expiredIntent).write(to: intentURL, options: .atomic)
        do { _ = try await cold.recoverApprovedPublication(); XCTFail("expired intent accepted") }
        catch { XCTAssertEqual(error as? Activation.Failure, .unavailable) }
        try originalIntent.write(to: intentURL, options: .atomic)
        let beforeBinding = try Realm(configuration: Boundary.Journal.configuration(fileURL: unknown.journalURL(in: root)))
        XCTAssertTrue(beforeBinding.objects(AIReviewJournalPosition.self).isEmpty)
        let recovered = try await cold.recoverApprovedPublication()
        XCTAssertEqual(recovered.pin, unknown)
        XCTAssertTrue(try recovered.journal.outbound(limit: 10).saves.isEmpty)
        XCTAssertEqual(stub.published.last, unknown)
        XCTAssertEqual(stub.published.count, 2)
        XCTAssertEqual(stub.created.count, 3)
        let again = try await coordinator().recoverApprovedPublication()
        XCTAssertEqual(again.pin, unknown)
        let wrongAccount = Boundary.LegacyRoutingPolicy.Session(container: scope.container, environment: scope.environment,
              accountFingerprint: "different", generation: UUID())
        let different = Activation(scope: wrongAccount, directory: root, backend: stub, lease: { true })
        do { _ = try await different.recoverApprovedPublication(); XCTFail("cross-account recovered") }
        catch { XCTAssertTrue(error is CocoaError) }
        stub.losePublishResponse = false

        // New, positively observed absence after reset requires a new explicit
        // action. No local journal, including A, is repurposed.
        stub.current = .absent
        do { _ = try await cold.resume(a.pin); XCTFail("unadvertised A adopted") }
        catch { XCTAssertEqual(error as? Activation.Failure, .unavailable) }
        let b = try await cold.enableExplicitly(expected: .absent, replacing: a.pin)
        XCTAssertNotEqual(b.pin, a.pin)
        XCTAssertNotEqual(b.pin, unknown)
        XCTAssertNotEqual(b.pin, stub.created[1])
        XCTAssertTrue(try b.journal.outbound(limit: 10).saves.isEmpty)
        _ = try await b.writer.synchronizeOnePage()
        XCTAssertEqual(stub.readZones, [b.pin.physicalZone])
        XCTAssertEqual(b.journal.cursor, Data([2]))
        XCTAssertEqual(a.journal.cursor, Data([8]))
        XCTAssertEqual(try a.journal.outbound(limit: 10).saves.map(Boundary.decode), [old])
    }

    @MainActor func testPinnedWriterDoesNotRebindQueuedOperationsToReplacement() async throws {
        typealias Pin = Boundary.IsolatedIncarnationPin
        final class Stub: Boundary.IsolatedIncarnationTransport {
            var published: Pin?
            var beforeSave: (() -> Void)?
            var missingZone: CKRecordZone.ID?
            var sent: [CKRecordZone.ID] = []
            var received: [CKRecordZone.ID] = []
            func readCurrentPin() async throws -> Pin? { published }
            func verifyDeployment() async throws { XCTFail("unpinned verification") }
            func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> {
                XCTFail("unpinned send"); return []
            }
            func receive(after cursor: Data?) async throws -> Boundary.TransportPage {
                XCTFail("unpinned receive"); return .init(records: [], cursor: Data([9]), moreComing: false)
            }
            func send(_ records: [CKRecord], into zone: CKRecordZone.ID) async throws -> Set<CKRecord.ID> {
                // Simulate replacement at the network boundary, after the
                // coordinator's check but before the remote save takes place.
                beforeSave?()
                sent.append(zone)
                if zone == missingZone { throw CKError(.zoneNotFound) }
                return Set(records.map(\.recordID))
            }
            func receive(from zone: CKRecordZone.ID, after cursor: Data?) async throws -> Boundary.TransportPage {
                received.append(zone)
                return .init(records: [], cursor: Data([9]), moreComing: false)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = Pin(container: "synthetic", environment: "Development", account: "A", incarnation: UUID())
        let b = Pin(container: a.container, environment: a.environment, account: a.account, incarnation: UUID())
        let config = try Boundary.Journal.configuration(fileURL: a.journalURL(in: root))
        let created = Boundary.Journal(realm: try Realm(configuration: config))
        let transport = Stub()
        transport.published = a
        let unopened = Boundary.JournalSync(journal: created, transport: transport, pin: a, directory: root, sessionIsCurrent: { true })
        func mustHold(_ writer: Boundary.JournalSync) async {
            do { _ = try await writer.synchronizeOnePage(); XCTFail("writer did not hold") }
            catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .incarnationUnavailable) }
        }
        await mustHold(unopened)
        try a.bindEmpty(created, directory: root)
        let op = Operation(id: UUID(), body: .reject(proposalID: UUID()))
        try created.enqueue([op])
        try created.receive([], from: nil, advancingTo: Data([8]))
        let reopened = Boundary.Journal(realm: try Realm(configuration: config))
        let writer = Boundary.JournalSync(journal: reopened, transport: transport, pin: a, directory: root, sessionIsCurrent: { true })
        let wrong = Boundary.JournalSync(journal: reopened, transport: transport, pin: b, directory: root, sessionIsCurrent: { true })
        let generic = Boundary.JournalSync(journal: reopened, transport: transport)
        await mustHold(generic)
        for publication in [nil, b] {
            transport.published = publication
            await mustHold(writer)
            await mustHold(wrong)
        }
        XCTAssertThrowsError(try b.bindEmpty(reopened, directory: root))
        XCTAssertThrowsError(try a.bindEmpty(reopened, directory: root))
        XCTAssertTrue(transport.sent.isEmpty)
        transport.published = a
        transport.beforeSave = { transport.published = b }
        await mustHold(writer)
        XCTAssertEqual(transport.sent, [a.physicalZone])
        XCTAssertTrue(transport.received.isEmpty)
        XCTAssertEqual(try reopened.outbound(limit: 10).saves.map(Boundary.decode), [op])
        XCTAssertEqual(reopened.cursor, Data([8]))
        // Legacy partial cleanup may leave a readable descriptor for A,
        // although the actual A zone has already disappeared.
        transport.published = a
        transport.beforeSave = nil
        transport.missingZone = a.physicalZone
        do { _ = try await writer.synchronizeOnePage(); XCTFail("missing pinned zone did not hold") }
        catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
        XCTAssertEqual(transport.sent, [a.physicalZone, a.physicalZone])
        let restored = Boundary.Journal(realm: try Realm(configuration: config))
        XCTAssertTrue(restored.hasZoneLossFence)
        XCTAssertEqual(restored.cursor, Data([8]))
        XCTAssertEqual(try restored.outbound(limit: 10).saves.map(Boundary.decode), [op])
        transport.missingZone = nil
        let restarted = Boundary.JournalSync(journal: restored, transport: transport, pin: a, directory: root, sessionIsCurrent: { true })
        do { _ = try await restarted.synchronizeOnePage(); XCTFail("restored queue bypassed fence") }
        catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
        XCTAssertEqual(transport.sent, [a.physicalZone, a.physicalZone])
        XCTAssertTrue(transport.received.isEmpty)
        transport.published = b
        let fresh = try Boundary.Journal(realm: Realm(configuration: Boundary.Journal.configuration(fileURL: b.journalURL(in: root))))
        try b.bindEmpty(fresh, directory: root)
        let next = Boundary.JournalSync(journal: fresh, transport: transport, pin: b, directory: root, sessionIsCurrent: { true })
        _ = try await next.synchronizeOnePage()
        XCTAssertEqual(transport.sent, [a.physicalZone, a.physicalZone])
        XCTAssertEqual(transport.received, [b.physicalZone])
        XCTAssertEqual(fresh.cursor, Data([9]))
    }
    #endif

    @MainActor func testJournalWriterHoldsMissingOrDeletedZoneWithPendingOutbox() async throws {
        final class Stub: Boundary.Transport {
            var fault: (String, CKError.Code)?
            var calls: [String] = []
            func visit(_ step: String) throws {
                calls.append(step)
                if let (at, code) = fault, at == step { throw CKError(code) }
            }
            func verifyDeployment() async throws { try visit("verify") }
            func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> {
                try visit("send")
                return [] // Unacknowledged write must remain durable.
            }
            func receive(after cursor: Data?) async throws -> Boundary.TransportPage {
                XCTAssertEqual(cursor, Data([7]))
                try visit("receive")
                return .init(records: [], cursor: Data([8]), moreComing: false)
            }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (step,code) in [("verify", CKError.Code.zoneNotFound), ("send", .userDeletedZone),
                            ("receive", .zoneNotFound), ("receive", .changeTokenExpired)] {
            let scope = Boundary.LegacyRoutingPolicy.Session(container: "synthetic", environment: "Development", accountFingerprint: UUID().uuidString, generation: UUID())
            let next = Boundary.LegacyRoutingPolicy.Session(container: scope.container, environment: scope.environment, accountFingerprint: scope.accountFingerprint, generation: UUID())
            let unrelated = Boundary.LegacyRoutingPolicy.Session(container: scope.container, environment: scope.environment, accountFingerprint: "other", generation: UUID())
            let fence = try Boundary.IsolatedZoneLossFence(directory: root, session: scope)
            let config = try Boundary.Journal.configuration(fileURL: scope.journalURL(in: root))
            let journal = Boundary.Journal(realm: try Realm(configuration: config))
            try journal.receive([], from: nil, advancingTo: Data([7]))
            let queued = Operation(id: UUID(), body: .reject(proposalID: UUID()))
            try journal.enqueue([queued])
            let stub = Stub()
            stub.fault = (step, code)
            let sync = Boundary.JournalSync(journal: journal, transport: stub, fence: fence)
            do {
                _ = try await sync.synchronizeOnePage()
                XCTFail("expected transport hold")
            } catch {
                if code == .changeTokenExpired { XCTAssertEqual((error as? CKError)?.code, code) }
                else { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
            }
            XCTAssertEqual(journal.cursor, Data([7]))
            XCTAssertEqual(try journal.outbound(limit: 10).saves.map(Boundary.decode), [queued])
            let original = stub.calls
            if step == "verify" { XCTAssertEqual(original, ["verify"]) }
            stub.fault = nil // A replacement now answering must not revive this writer.
            if code == .changeTokenExpired {
                _ = try await sync.synchronizeOnePage()
                XCTAssertEqual(journal.cursor, Data([8]))
            } else {
                do { _ = try await sync.synchronizeOnePage(); XCTFail("held writer retried") }
                catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
                XCTAssertEqual(stub.calls, original)
                XCTAssertEqual(journal.cursor, Data([7]))
            }
            let reopened = Boundary.Journal(realm: try Realm(configuration: config))
            XCTAssertEqual(try reopened.outbound(limit: 10).saves.map(Boundary.decode), [queued])
            XCTAssertEqual(reopened.hasZoneLossFence, code != .changeTokenExpired)
            let sameFence = try Boundary.IsolatedZoneLossFence(directory: root, session: next)
            let otherFence = try Boundary.IsolatedZoneLossFence(directory: root, session: unrelated)
            XCTAssertNoThrow(try otherFence.requireOpen())
            if code != .changeTokenExpired {
                let restartedStub = Stub()
                let restarted = Boundary.JournalSync(journal: reopened, transport: restartedStub)
                do { _ = try await restarted.synchronizeOnePage(); XCTFail("reopened writer retried") }
                catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
                XCTAssertTrue(restartedStub.calls.isEmpty)
                let child = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
                let stagedConfig = try Boundary.Journal.configuration(fileURL: next.journalURL(in: child))
                let staged = Boundary.Journal(realm: try Realm(configuration: stagedConfig))
                try staged.receive([], from: nil, advancingTo: Data([7]))
                try staged.enqueue([queued])
                let stagedWriter = Boundary.JournalSync(journal: staged, transport: restartedStub, fence: sameFence)
                do { _ = try await stagedWriter.synchronizeOnePage(); XCTFail("stage bypassed account fence") }
                catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
                XCTAssertTrue(restartedStub.calls.isEmpty)
                XCTAssertEqual(staged.cursor, Data([7]))
                XCTAssertEqual(try staged.outbound(limit: 10).saves.map(Boundary.decode), [queued])
                for wrongFence in [nil, otherFence] {
                    let bypass = Boundary.JournalSync(journal: staged, transport: restartedStub, fence: wrongFence)
                    do { _ = try await bypass.synchronizeOnePage(); XCTFail("incorrectly scoped stage was allowed") }
                    catch { XCTAssertEqual(error as? Boundary.JournalSync.Failure, .zoneUnavailable) }
                }
                XCTAssertTrue(restartedStub.calls.isEmpty)
                let other = Boundary.Journal(realm: try Realm(configuration: Boundary.Journal.configuration(fileURL: unrelated.journalURL(in: child))))
                try other.receive([], from: nil, advancingTo: Data([7]))
                try other.enqueue([queued])
                let otherWriter = Boundary.JournalSync(journal: other, transport: restartedStub, fence: otherFence)
                _ = try await otherWriter.synchronizeOnePage()
                XCTAssertEqual(other.cursor, Data([8]))
            } else {
                XCTAssertNoThrow(try sameFence.requireOpen())
            }
        }
    }

    @MainActor func testTransportCoordinatorFailsClosedAndRetriesPartialAcknowledgement() async throws {
        final class Stub: Boundary.Transport {
            enum Denied: Error { case deployment, switched }
            var checks = 0
            var denyCheck: Int?
            var sent: [[CKRecord.ID]] = []
            var acknowledged: Set<CKRecord.ID> = []
            var received: [Data?] = []
            var page = Boundary.TransportPage(records: [], cursor: Data([1]), moreComing: true)
            func verifyDeployment() async throws {
                checks += 1
                if denyCheck == checks { throw checks == 1 ? Denied.deployment : Denied.switched }
            }
            func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> {
                sent.append(records.map(\.recordID))
                return acknowledged
            }
            func receive(after cursor: Data?) async throws -> Boundary.TransportPage {
                received.append(cursor)
                return page
            }
        }

        let config = Realm.Configuration(inMemoryIdentifier: UUID().uuidString, objectTypes: [AIReviewJournalEntry.self, AIReviewJournalPosition.self])
        let journal = Boundary.Journal(realm: try Realm(configuration: config))
        let first = Operation(id: UUID(), body: .reject(proposalID: UUID()))
        let second = Operation(id: UUID(), body: .reject(proposalID: UUID()))
        let firstID = try Boundary.encode(first).recordID, secondID = try Boundary.encode(second).recordID
        try journal.enqueue([first, second])
        let stub = Stub()
        let sync = Boundary.JournalSync(journal: journal, transport: stub)

        stub.denyCheck = 1
        do { _ = try await sync.synchronizeOnePage(); XCTFail("Missing provisioning must block sync") }
        catch Stub.Denied.deployment {}
        XCTAssertTrue(stub.sent.isEmpty)
        XCTAssertTrue(stub.received.isEmpty)
        XCTAssertNil(journal.cursor)

        stub.denyCheck = nil
        stub.acknowledged = [firstID]
        let more = try await sync.synchronizeOnePage()
        XCTAssertTrue(more)
        XCTAssertEqual(Set(stub.sent[0]), [firstID, secondID])
        XCTAssertEqual(try journal.outbound(limit: 10).saves.map(\.recordID), [secondID])
        XCTAssertEqual(journal.cursor, Data([1]))

        // A successful upload cannot clear its outbox when the identity guard
        // fails after that network await. The idempotent retry recovers it.
        stub.acknowledged = [secondID]
        stub.denyCheck = stub.checks + 2
        do { _ = try await sync.synchronizeOnePage(); XCTFail("Identity changed") }
        catch Stub.Denied.switched {}
        XCTAssertEqual(try journal.outbound(limit: 10).saves.map(\.recordID), [secondID])
        XCTAssertEqual(stub.received.count, 1)
        XCTAssertEqual(journal.cursor, Data([1]))

        stub.denyCheck = nil
        stub.page = .init(records: [try Boundary.encode(second)], cursor: Data([2]), moreComing: false)
        let finalMore = try await sync.synchronizeOnePage()
        XCTAssertFalse(finalMore)
        XCTAssertEqual(stub.sent.last, [secondID])
        XCTAssertEqual(stub.received.last, Data([1]))
        XCTAssertEqual(journal.cursor, Data([2]))
        XCTAssertTrue(try journal.outbound(limit: 10).saves.isEmpty)
    }

    func testDevelopmentTransportRequiresCorrectSignedEntitlementFields() throws {
        let container = "iCloud.com.example.synthetic"
        let apnsOnly: [String: Any] = ["aps-environment": "development", "com.apple.developer.icloud-container-identifiers": [container]]
        XCTAssertThrowsError(try Boundary.requireDevelopmentEntitlements(apnsOnly, containerID: container))
        var cloud = apnsOnly
        cloud["com.apple.developer.icloud-services"] = ["CloudKit"]
        cloud["com.apple.developer.icloud-container-environment"] = "Production"
        XCTAssertThrowsError(try Boundary.requireDevelopmentEntitlements(cloud, containerID: container))
        cloud["com.apple.developer.icloud-container-environment"] = "Development"
        XCTAssertThrowsError(try Boundary.requireDevelopmentEntitlements(cloud, containerID: "iCloud.com.example.other"))
        XCTAssertNoThrow(try Boundary.requireDevelopmentEntitlements(cloud, containerID: container))
        let main = "iCloud.com.limuraproducts.novelspeaker"
        cloud["com.apple.developer.icloud-container-identifiers"] = [main]
        XCTAssertThrowsError(try Boundary.requireDevelopmentEntitlements(cloud, containerID: main))
    }
}

// The NovelSpeakerTests scheme tests the Debug app; the test target itself has no DEBUG define.
#if targetEnvironment(simulator)
extension AIReviewCloudBoundaryTests {
    @MainActor func testDevelopmentDuplicateUUIDRequiresExactBodyBeforeAcknowledgingOutbox() async throws {
        typealias Dev=Boundary.DevelopmentSmokeTransport
        let novel="synthetic-review-smoke-"+UUID().uuidString
        let zone=CKRecordZone.ID(zoneName:"test-"+UUID().uuidString,ownerName:CKCurrentUserDefaultName)
        let page=Boundary.PageProof(novelID:novel,chapter:1,contentHash:String(repeating:"a",count:64),ruleIdentity:"japanese")
        let first=Boundary.SlotProof(page:page,location:0,length:7)
        let other=Boundary.SlotProof(page:page,location:9,length:7)
        let id=UUID()
        let sent=Operation(id:id,body:.humanClear(slot:first))
        let different=Operation(id:id,body:.humanClear(slot:other))
        let alternate=Operation(id:id,body:.humanClear(slot:.init(
            page:.init(novelID:"another-synthetic-novel",chapter:1,contentHash:page.contentHash,ruleIdentity:page.ruleIdentity),
            location:0,length:7)))
        func remote(_ operation:Operation,in location:CKRecordZone.ID,type:String=Dev.operationType)throws->CKRecord {
            let local=try Boundary.encode(operation)
            let result=CKRecord(recordType:type,recordID:.init(recordName:local.recordID.recordName,zoneID:location))
            for key in ["schemaVersion","payload"] {result[key]=local[key]}
            return result
        }
        func serverConflict(_ saved:CKRecord)->Error {
            NSError(domain:CKError.errorDomain,code:CKError.Code.serverRecordChanged.rawValue,
                    userInfo:[CKRecordChangedErrorServerRecordKey:saved])
        }
        let local=try Boundary.encode(sent)
        let same=try remote(sent,in:zone)
        let conflicting=try remote(different,in:zone)
        let out=Boundary.Journal(realm:try Realm(configuration:Realm.Configuration(
            inMemoryIdentifier:UUID().uuidString,objectTypes:[AIReviewJournalEntry.self,AIReviewJournalPosition.self])))
        try out.enqueue([sent])
        let snapshot=conflicting["payload"] as? Data
        final class Stub:Boundary.Transport {
            let sendResult:(CKRecord)throws->CKRecord.ID?
            var received=false
            init(ack:@escaping (CKRecord)throws->CKRecord.ID?){sendResult=ack}
            func verifyDeployment()async throws{}
            func send(_ records:[CKRecord])async throws->Set<CKRecord.ID>{try Set(records.compactMap(sendResult))}
            func receive(after cursor:Data?)async throws->Boundary.TransportPage {
                received=true;return .init(records:[],cursor:Data([1]),moreComing:false)
            }
        }
        let refusal=Stub(ack:{try Dev.acknowledgement(for:$0,result:.failure(serverConflict(conflicting)),zone:zone,novelID:novel)})
        do {
            _ = try await Boundary.JournalSync(journal:out,transport:refusal).synchronizeOnePage()
            XCTFail("Different immutable body must not ACK")
        } catch Boundary.Invalid.reusedID {}
        XCTAssertFalse(refusal.received)
        XCTAssertEqual(conflicting["payload"] as? Data,snapshot)
        XCTAssertEqual(try out.outbound(limit:10).saves.map(Boundary.decode),[sent])
        XCTAssertNil(out.cursor)
        for invalid in [
            try remote(alternate,in:zone),
            try remote(sent,in:.init(zoneName:"wrong",ownerName:CKCurrentUserDefaultName)),
            try remote(sent,in:zone,type:Dev.deploymentType)
        ] {
            XCTAssertThrowsError(try Dev.acknowledgement(for:local,result:.failure(serverConflict(invalid)),zone:zone,novelID:novel))
        }
        XCTAssertEqual(try Dev.acknowledgement(for:local,result:.success(same),zone:zone,novelID:novel),local.recordID)
        let retry=Stub(ack:{try Dev.acknowledgement(for:$0,result:.failure(serverConflict(same)),zone:zone,novelID:novel)})
        _ = try await Boundary.JournalSync(journal:out,transport:retry).synchronizeOnePage()
        XCTAssertTrue(retry.received)
        XCTAssertTrue(try out.outbound(limit:10).saves.isEmpty)
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension AIReviewCloudBoundaryTests {
    @MainActor func testAuthoredLegacyFenceRejectsWholeBookWithoutAcknowledgingMixedPage() throws {
        typealias Fence = AIReviewCloudBoundary.AuthoredLegacyWriteFence
        let base=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString))
        let types=base.schema.objectSchema.compactMap{$0.objectClass as? ObjectBase.Type}
        let fixture=try IsolatedCurrentStateFixture(objectTypes:types+[AIReviewBodyAuthorityRecord.self])
        let realm=try fixture.open()
        let book=RealmNovel(),ordinary=RealmNovel(),content="「合成」",rule=DialogueDetectionRule.japanese
        book.novelID="synthetic-fence-"+UUID().uuidString;book.type = .UserCreated;book.dialogueDetectionRuleRaw=rule.rawValue
        ordinary.novelID="test-unowned-"+UUID().uuidString;ordinary.type = .UserCreated
        let managed=book.novelID,unmanaged=ordinary.novelID
        try realm.write {
            realm.add([book,ordinary])
            RealmStoryBulk.SetStoryWith(realm:realm,story:.init(url:"",subtitle:"",content:content,novelID:managed,chapterNumber:1,downloadDate:Date(timeIntervalSince1970:1)))
            RealmStoryBulk.SetStoryWith(realm:realm,story:.init(url:"",subtitle:"",content:content,novelID:unmanaged,chapterNumber:1,downloadDate:Date(timeIntervalSince1970:1)))
        }
        let head=AIAnalysisRealmStore.IsolatedBodyRetirement.Head(page:.init(novelID:managed,chapter:1,
            contentHash:ManualDialogueDetector.hash(content),ruleIdentity:rule.rawValue),version:1,token:UUID())
        let authority=try AIAnalysisRealmStore.IsolatedBodyRetirement(realm:realm,authorizedHead:head)
        try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority,head:head)
        let ownedPerson=RealmManualDialoguePerson(),otherPerson=RealmManualDialoguePerson(),assignment=RealmManualDialogueAssignment()
        let settings=RealmSpeakerSetting()
        try realm.write {
            ownedPerson.novelID=managed;ownedPerson.name="managed"
            otherPerson.novelID=unmanaged;otherPerson.name="ordinary"
            assignment.novelID=managed;assignment.chapterNumber=1
            settings.name="test-unrelated";realm.add(settings)
            realm.add([ownedPerson,otherPerson]);realm.add(assignment)
        }
        let ownedStory=try XCTUnwrap(realm.object(ofType:RealmStoryBulk.self,
            forPrimaryKey:RealmStoryBulk.CreateUniqueBulkID(novelID:managed,chapterNumber:1)))
        let otherStory=try XCTUnwrap(realm.object(ofType:RealmStoryBulk.self,
            forPrimaryKey:RealmStoryBulk.CreateUniqueBulkID(novelID:unmanaged,chapterNumber:1)))
        var lease=true
        XCTAssertThrowsError(try Fence(realm:realm,lease:{lease})) // no implicit opt-in
        XCTAssertThrowsError(try Fence(realm:base,selected:true,lease:{lease}))
        let fence=try Fence(realm:realm,selected:true,lease:{lease})

        // Actual IceCream candidates, not inferred from user-facing visibility.
        let peoplePush=SyncObject<RealmManualDialoguePerson,Object,Object,Object>(realmConfiguration:realm.configuration,type:RealmManualDialoguePerson.self)
        var peopleRecords:[CKRecord]=[]
        peoplePush.pipeToEngine={ rows,_ in peopleRecords=rows }
        peoplePush.pushLocalObjectsToCloudKit()
        XCTAssertEqual(Set(peopleRecords.map(\.recordID)),Set([ownedPerson.recordID,otherPerson.recordID]))
        let all=[book.record,assignment.record,ownedStory.record,otherStory.record,settings.record]+peopleRecords
        let mixed=fence.plan(records:all,deletes:[ownedPerson.recordID,assignment.recordID,otherPerson.recordID])
        XCTAssertEqual(Set(mixed.records.map(\.recordID)),Set([otherStory.recordID,otherPerson.recordID,settings.recordID]))
        XCTAssertEqual(mixed.deletes,[otherPerson.recordID]);XCTAssertFalse(mixed.checkpointEligible)
        XCTAssertFalse(try fence.commitEligiblePage(records:all,deletes:[],apply:{_,_ in XCTFail("mixed page applied")},
            acknowledge:{_ in XCTFail("mixed page ACK")}))
        let incoming=CKRecord(recordType:RealmManualDialoguePerson.recordType,
            recordID:.init(recordName:"new-id",zoneID:RealmManualDialoguePerson.zoneID))
        incoming["id"]="new-id" as NSString;incoming["novelID"]=managed as NSString
        XCTAssertEqual(fence.route(id:incoming.recordID,record:incoming),.managed)
        XCTAssertEqual(fence.route(id:incoming.recordID),.unresolved)
        let siblingBulk=CKRecord.ID(recordName:RealmStoryBulk.CreateUniqueBulkID(novelID:managed,chapterNumber:101),zoneID:RealmStoryBulk.zoneID)
        XCTAssertEqual(fence.route(id:siblingBulk),.managed)
        let rename=ownedPerson.record;rename["novelID"]=unmanaged as NSString
        XCTAssertEqual(fence.route(id:rename.recordID,record:rename),.managed)

        // Re-open protection after pause; don't give legacy a write path back.
        try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.pause(realm,novel:managed,chapter:1)
        let opened=try fixture.open(),paused=try Fence(realm:opened,selected:true,lease:{lease})
        XCTAssertEqual(paused.route(id:ownedStory.recordID,record:ownedStory.record),.managed)
        XCTAssertEqual(paused.route(id:assignment.recordID),.managed)
        XCTAssertThrowsError(try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.requireActive(opened,page:head.page))
        XCTAssertThrowsError(try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.requireNoUnportableMarker(opened,novels:[managed]))
        XCTAssertNoThrow(try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.requireNoUnportableMarker(opened,novels:[unmanaged]))

        let checkpointID="synthetic-legacy-checkpoint"
        func saveAck(_ db:Realm) {
            let receipt=AIReviewBodyAuthorityRecord();receipt.id=checkpointID;receipt.payload=Data([1]);db.add(receipt)
        }
        let otherID=otherPerson.id,otherRecord=otherPerson.record
        func applyOther(_ db:Realm,_ page:Fence.Delivery)throws {
            XCTAssertEqual(page.records.map(\.recordID),[otherRecord.recordID])
            try XCTUnwrap(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:otherID)).name="ordinary change"
        }
        XCTAssertThrowsError(try paused.commitEligiblePage(records:[otherRecord],deletes:[],apply:{db,page in
            try applyOther(db,page);lease=false
        },acknowledge:{_ in XCTFail("stale lease ACK")}))
        XCTAssertEqual(otherPerson.name,"ordinary")
        XCTAssertNil(opened.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:checkpointID))
        lease=true
        XCTAssertTrue(try paused.commitEligiblePage(records:[otherRecord],deletes:[],apply:applyOther,acknowledge:saveAck))
        XCTAssertEqual(otherPerson.name,"ordinary change")
        XCTAssertNotNil(opened.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:checkpointID))
    }
}
#endif

#if targetEnvironment(simulator)
extension AIReviewCloudBoundaryTests {
    @MainActor func testFinalRejectedPeoplePruneKeepsFixedChapterAndManualReferences() throws {
        let realm = try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
        let novel = "synthetic-prune-" + UUID().uuidString, rule = DialogueDetectionRule.japanese
        let text = "地の文。「検証」", hash = ManualDialogueDetector.hash(text)
        let range = try XCTUnwrap(ManualDialogueDetector.candidates(text, rule: rule).first?.range)
        let origin = AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: 1, contentHash: hash, rule: rule.rawValue, mode: .people)
        let orphan = UUID().uuidString, assigned = UUID().uuidString, supported = UUID().uuidString
        let manual = UUID().uuidString, noOrigin = UUID().uuidString
        func row(_ id: String) -> RealmManualDialoguePerson? {
            realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)
        }
        func receipt(_ chapter: Int, people: [String]) throws -> RealmManualDialogueAIPhaseReceipt {
            let item = RealmManualDialogueAIPhaseReceipt()
            item.id = AIAnalysisRealmStore.pendingPhaseID(novelID: novel, chapter: chapter, contentHash: hash, rule: rule.rawValue, mode: .people)
            item.runID = UUID().uuidString; item.novelID = novel; item.chapter = chapter
            item.contentHash = hash; item.ruleIdentity = rule.rawValue; item.phase = AIAnalysisMode.people.rawValue
            item.personIDsJSON = String(decoding: try JSONEncoder().encode(people), as: UTF8.self)
            return item
        }
        try realm.write {
            let book = RealmNovel(); book.novelID = novel; book.type = .UserCreated; book.dialogueDetectionRuleRaw = rule.rawValue
            realm.add(book)
            for chapter in 1...3 {
                RealmStoryBulk.SetStoryWith(realm: realm, story: .init(url: "", subtitle: "", content: text, novelID: novel,
                    chapterNumber: chapter, downloadDate: Date(timeIntervalSince1970: 0)))
            }
            for (id, name) in [(orphan,"不要"),(assigned,"割当あり"),(supported,"別ページ"),(manual,"手動確定"),(noOrigin,"来歴不明")] {
                let person = RealmManualDialoguePerson(); person.id = id; person.novelID = novel; person.name = name
                person.aiReviewOrigin = id == noOrigin ? "" : origin
                person.aiReviewState = id == manual ? "" : AIAnalysisRealmStore.pendingState
                realm.add(person)
            }
            realm.add(try receipt(1, people: [orphan, assigned, supported, manual, noOrigin]))
            realm.add(try receipt(2, people: [supported]))
            try FixedChapterDialogueAssignments.put(realm, novelID: novel, chapter: 3,
                .init(bodyHash: hash, entries: [.init(location: range.location, length: range.length,
                     kind: "person", personID: assigned, speakerID: "", writeID: UUID().uuidString)]))
        }

        // No decision yet: the actual persisted candidates all still exist.
        XCTAssertNotNil(row(orphan))
        XCTAssertEqual(realm.objects(RealmManualDialogueAssignment.self).count, 0, "Only the detached fixed chapter link protects this person")
        try realm.write { try AIAnalysisRealmStore.settleIsolatedPending(realm: realm, novelID: novel, chapters: [1], accept: false) }
        XCTAssertNil(row(orphan))
        XCTAssertNotNil(row(assigned))
        XCTAssertEqual(try FixedChapterDialogueAssignments.read(realm, novelID: novel, chapter: 3)?.entries.first?.personID, assigned)
        XCTAssertNotNil(row(supported))
        XCTAssertNotNil(row(noOrigin), "A historical row with missing origin cannot be proven disposable")
        XCTAssertEqual(row(manual)?.name, "手動確定")
        XCTAssertEqual(row(manual)?.aiReviewState, "")
        XCTAssertEqual(realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: origin)?.disposition, AIAnalysisRealmStore.rejectedState)
        try realm.write { try AIAnalysisRealmStore.settleIsolatedPending(realm: realm, novelID: novel, chapters: [1], accept: false) }
        XCTAssertNil(row(orphan), "A duplicate decision must not recreate a removed candidate")
        XCTAssertNotNil(row(supported))
    }
}
#endif

#if targetEnvironment(simulator)
extension AIReviewCloudBoundaryTests {
    @MainActor func testRetiredAdoptionMigrationKeepsOrdinaryDataAndDirectCursor() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("retired-ai-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:dir) }
        let file=dir.appendingPathComponent("synthetic.realm")
        let types:[ObjectBase.Type]=[RealmManualDialogueAutoGuard.self,RealmManualDialoguePerson.self,
                                    RealmManualDialogueChapterAssignments.self,RealmManualDialogueAIPhaseReceipt.self]
        try autoreleasepool {
            let old=try Realm(configuration:.init(fileURL:file,schemaVersion:37,objectTypes:types))
            try old.write {
                for id in ["review-adoption:"+String(repeating:"a",count:64),String(repeating:"b",count:64)] {
                    let row=RealmManualDialogueAutoGuard();row.id=id;old.add(row)
                }
                let person=RealmManualDialoguePerson();person.id="confirmed-cast";person.novelID="fixture";person.name="人物";old.add(person)
                let page=RealmManualDialogueChapterAssignments()
                page.id="chapter";page.novelID="fixture";page.chapterNumber=1;page.payload=Data([1,2,3]);old.add(page)
                let cursor=RealmManualDialogueAIPhaseReceipt()
                cursor.id="direct-progress:fixture";cursor.disposition=AIAnalysisRealmStore.directProgress;old.add(cursor)
            }
        }
        let realm=try Realm(configuration:.init(fileURL:file,schemaVersion:RealmUtil.currentSchemaVersion,
                                               migrationBlock:RealmUtil.MigrateFunc,objectTypes:types))
        XCTAssertEqual(Array(realm.objects(RealmManualDialogueAutoGuard.self).map(\.id)),[String(repeating:"b",count:64)])
        XCTAssertEqual(realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:"confirmed-cast")?.name,"人物")
        XCTAssertEqual(realm.object(ofType:RealmManualDialogueChapterAssignments.self,forPrimaryKey:"chapter")?.payload,Data([1,2,3]))
        XCTAssertEqual(realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:"direct-progress:fixture")?.disposition,
                       AIAnalysisRealmStore.directProgress)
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
            }
            let before = try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1)
            if phases.infersSpeakers {
                XCTAssertEqual(before?.entries.first(where: {$0.range == second.range})?.kind, "normal")
                XCTAssertEqual(before?.entries.first(where: {$0.range == first.range})?.personID,
                               phases.extractsPeople ? candidate.id : existing.id)
            } else { XCTAssertNil(before) }
            XCTAssertTrue(db.objects(RealmManualDialogueAssignment.self).isEmpty)
            XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count, 1)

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
            XCTAssertEqual(dest.objects(RealmManualDialogueAIPhaseReceipt.self).first?.runID, draft.directRunID)
            try db.write { ManualDialogueStore.pruneDetachedReceipts(db,novelID: novel,chapter: 1,oldHash: snapshot.hash) }
            XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count, 1)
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
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).first?.phase, AIAnalysisMode.people.rawValue)
        draft.pages[0].dialogue = .init(quotes:snap.quotes.map{.init(id:$0.id,personID:nil)})
        try db.write {RealmStoryBulk.SetStoryWith(realm: db, story: story("追記。" + text))}
        XCTAssertThrowsError(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db,draft:draft)})
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).first?.phase, AIAnalysisMode.people.rawValue)
        XCTAssertNil(try FixedChapterDialogueAssignments.read(db, novelID: novel, chapter: 1))
        try db.write {RealmStoryBulk.SetStoryWith(realm: db, story: story(text))}
        XCTAssertEqual(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm: db,draft:draft)}, .init())
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).first?.phase, AIAnalysisMode.dialogue.rawValue)
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).count, 1)
        var next = try AIBatchDraft.begin(first: 1,last: 1,source: snap,rule: rule.rawValue,
                       connectionID: UUID().uuidString,identity: String(repeating:"a",count:64),phases:.both)
        next.directRunID = UUID().uuidString
        try db.write {try AIAnalysisRealmStore.beginDirectRun(realm:db,draft:next)}
        XCTAssertThrowsError(try db.write {try AIAnalysisRealmStore.applyDirectCompletedPhases(realm:db,draft:draft)})
        XCTAssertEqual(db.objects(RealmManualDialogueAIPhaseReceipt.self).first?.runID, next.directRunID)
    }
}
#endif
