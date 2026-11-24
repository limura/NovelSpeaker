import CloudKit
import Foundation
import IceCream
import RealmSwift

/// Phase 2 seam only. Nothing in the app currently calls this type or opens this zone.
enum AIReviewCloudBoundary {
    static let zoneID = CKRecordZone.ID(zoneName: "ManualDialogueAIReviewV1", ownerName: CKCurrentUserDefaultName)
    static let recordType = "ManualDialogueAIReviewOperationV1"
    private static let payloadLimit = 128 * 1024

    enum Invalid: Error, Equatable { case envelope, operation, reusedID }
    enum Target: String, Codable, Hashable { case person, assignment }

    struct PageProof: Codable, Hashable {
        let novelID:String,chapter:Int,contentHash:String,ruleIdentity:String
        var valid:Bool {
            !novelID.isEmpty && novelID.utf8.count<=2048 && chapter>0 &&
            contentHash.utf8.count==64 && contentHash.utf8.allSatisfy{(48...57).contains($0) || (97...102).contains($0)} &&
            !ruleIdentity.isEmpty && ruleIdentity.utf8.count<=128
        }
    }
    struct SlotProof: Codable, Equatable {
        let page:PageProof
        let location:Int,length:Int
        var valid:Bool {page.valid && location>=0 && length>0 && location<=Int.max-length}
    }

    struct PersonProof: Codable, Equatable {
        let page:PageProof
        let evidence:String
        var valid:Bool {page.valid && !evidence.isEmpty && evidence.count<=500}
    }

    /// Pure boundary to be exercised before any legacy SyncObject is wired.
    /// The caller must derive managed IDs from the complete durable operation
    /// log, including decided/tombstoned proposals and previously managed IDs.
    struct LegacyRoutingPolicy {
        struct Session:Equatable {
            let container:String,environment:String,accountFingerprint:String
            let generation:UUID

            /// Generation is a process authorization token, not part of the
            /// durable file. An account can reopen its own inbox after restart.
            func journalURL(in directory:URL)throws->URL {
                guard directory.isFileURL else{throw Invalid.envelope}
                let parts=[container,environment,accountFingerprint,AIReviewCloudBoundary.zoneID.zoneName]
                guard parts.allSatisfy({!$0.isEmpty && $0.utf8.count<=2048}) else{throw Invalid.envelope}
                // Length prefix every component to avoid delimiter collisions;
                // no raw account identifier becomes part of the filename.
                let scope=parts.map{String($0.utf8.count)+":"+$0}.joined()
                return directory.appendingPathComponent("review-v2-"+AIAnalysisSnapshot.digest(scope)+".realm")
            }
        }
        struct RowKey:Hashable {
            let target:Target
            let id:UUID
        }
        struct Claims:Equatable {
            var rows:Set<RowKey>=[]
            var slots:[SlotProof]=[]
        }
        enum Decision:Equatable {
            case holdUntilBootstrap
            case holdWrongSession
            case ordinaryLegacy
            case typedOnly
            // This different row is real human data. Preserve it; the caller
            // must reconcile the pending AI slot without dropping the hand row.
            case preserveHumanAtManagedSlot
        }
        enum Direction {case inbound,outbound}
        enum Change {case save,delete}
        private(set) var session:Session
        private var claims=Claims()
        private var ready=false
        init(session:Session){self.session=session}
        var bootstrapped:Bool {ready}

        // Account changes invalidate all verified claims and the prior lease
        // immediately; the previous account's journal remains separate.
        mutating func begin(_ newSession:Session) {
            session=newSession;claims=Claims();ready=false
        }
        @discardableResult mutating func update(_ incoming:Claims,final:Bool,session source:Session)->Bool {
            guard source==session else{return false}
            claims.rows.formUnion(incoming.rows)
            for slot in incoming.slots where slot.valid && !claims.slots.contains(slot){claims.slots.append(slot)}
            ready=ready || final
            return true
        }
        // Legacy envelopes carry the chapter/range and body digest, but not
        // the rule. Matching any claimed version is deliberately conservative.
        fileprivate func legacySlotCandidate(novelID:String?,chapter:Int?,hash:String?,location:Int?,length:Int?)->SlotProof? {
            claims.slots.first{$0.page.novelID==novelID && $0.page.chapter==chapter && $0.page.contentHash==hash && $0.location==location && $0.length==length}
        }
        func route(_ direction:Direction,change:Change,row:RowKey,slot:SlotProof?=nil,session source:Session)->Decision {
            guard source==session else{return .holdWrongSession}
            guard ready else{return .holdUntilBootstrap}
            // Physical deletes don't carry novel or slot data; a managed
            // UUID remains reserved even if the object isn't currently live.
            if claims.rows.contains(row){return .typedOnly}
            if case .save=change,row.target == .assignment,
               let slot,claims.slots.contains(slot){return .preserveHumanAtManagedSlot}
            return .ordinaryLegacy
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Whole-book exclusion in a prepared new-authored Realm. Scope is
    /// derived from durable markers (active OR paused), never from an
    /// incoming record's self-reported ownership or an ephemeral UI flag.
    /// Ordinary SyncEngine setup has no caller for this diagnostic seam.
    struct AuthoredLegacyWriteFence {
        enum Decision:Equatable {case ordinary,managed,unresolved}
        enum Family:CaseIterable {
            case novel,stories,people,assignments
            var requestIdentity:(CKRecordZone.ID,String,String) {
                switch self {
                case .novel:return (RealmNovel.zoneID,RealmNovel.recordType,"novelID")
                case .stories:return (RealmStoryBulk.zoneID,RealmStoryBulk.recordType,"id")
                case .people:return (RealmManualDialoguePerson.zoneID,RealmManualDialoguePerson.recordType,"id")
                case .assignments:return (RealmManualDialogueAssignment.zoneID,RealmManualDialogueAssignment.recordType,"id")
                }
            }
        }
        private let realm:Realm
        private let current:()->Bool
        init(realm:Realm,selected:Bool=false,lease:@escaping()->Bool)throws {
            guard selected,realm.configuration.inMemoryIdentifier==nil,IsolatedCurrentStateFixture.permits(realm),
                  realm.schema.objectSchema.contains(where:{$0.className==AIReviewBodyAuthorityRecord.className()})
            else{throw IntentFailure.notOffline}
            self.realm=realm;self.current=lease
        }
        func route(id:CKRecord.ID,record:CKRecord?=nil)->Decision {
            guard current() else{return .unresolved}
            guard let family=Family.allCases.first(where:{$0.requestIdentity.0==id.zoneID}) else {
                // The old receive dispatcher chooses by type, not zone.
                // A protected type in an unexpected zone is not unrelated.
                if let record,Family.allCases.contains(where:{$0.requestIdentity.1==record.recordType}) {
                    return .unresolved
                }
                return .ordinary
            }
            guard let owned=try? AIAnalysisRealmStore.IsolatedAuthoredEnrollment.protectedNovelIDs(realm) else{return .unresolved}
            guard !owned.isEmpty else{return .ordinary}
            let name=id.recordName
            guard !name.isEmpty,name.utf8.count<=4096 else{return .unresolved}
            let localNovel:String?
            switch family {
            case .novel:localNovel=name
            case .stories:
                // Never inflate base64/compressed IDs from the network. Match
                // known canonical owners or a same-ID live/tombstoned row.
                let canon=name.split(separator:":",maxSplits:1,omittingEmptySubsequences:false)
                guard canon.count==2,let prefix=Int(canon[0]),String(prefix)==canon[0],prefix>=0,
                      RealmStoryBulk.bulkCount>0,prefix % RealmStoryBulk.bulkCount==0 else{return .unresolved}
                if owned.contains(where:{RealmStoryBulk.CreateUniqueID(novelID:$0,chapterNumber:prefix)==name}){
                    return .managed
                }
                localNovel=realm.object(ofType:RealmStoryBulk.self,forPrimaryKey:name)?.novelID
                if let reported=record?["novelID"] as? String {
                    guard reported.utf8.count<=4096,
                          RealmStoryBulk.CreateUniqueID(novelID:reported,chapterNumber:prefix)==name,
                          record?["chapterNumber"] as? Int==prefix else{return .unresolved}
                }
            case .people:localNovel=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:name)?.novelID
            case .assignments:localNovel=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:name)?.novelID
            }
            // Deletions use the canonical ID or the still-present local
            // owner, even when the local object is a soft tombstone.
            if let localNovel,owned.contains(localNovel){return .managed}
            guard let record else {return localNovel?.isEmpty==false ? .ordinary : .unresolved}
            let (_,type,primary)=family.requestIdentity
            guard record.recordID==id,record.recordType==type,record[primary] as? String==name,
                  let reported=record["novelID"] as? String,!reported.isEmpty else{return .unresolved}
            if owned.contains(reported){return .managed}
            if let localNovel,localNovel != reported {return .unresolved}
            return .ordinary
        }
        struct Delivery {
            let records:[CKRecord],deletes:[CKRecord.ID]
            let checkpointEligible:Bool
        }
        /// Plans both incoming and outgoing candidate selection. A legacy
        /// checkpoint must not acknowledge a mixed page that contained an
        /// excluded or unidentifiable record; caller may process unrelated
        /// ordinary records idempotently while a mixed page is held.
        func plan(records:[CKRecord],deletes:[CKRecord.ID])->Delivery {
            var accepted=[CKRecord](),removed=[CKRecord.ID](),complete=current()
            for row in records {
                if route(id:row.recordID,record:row) == .ordinary {accepted.append(row)}
                else {complete=false}
            }
            for id in deletes {
                if route(id:id) == .ordinary {removed.append(id)}
                else {complete=false}
            }
            guard current() else{return .init(records:[],deletes:[],checkpointEligible:false)}
            return .init(records:accepted,deletes:removed,checkpointEligible:complete)
        }

        /// A future app-owned synchronous importer can move its own Realm
        /// checkpoint with the ordinary rows. IceCream's defaults cursor
        /// cannot participate in this transaction and is not changed here.
        func commitEligiblePage(records:[CKRecord],deletes:[CKRecord.ID],
                                apply:(Realm,Delivery)throws->Void,acknowledge:(Realm)throws->Void)throws->Bool {
            guard !realm.isInWriteTransaction else{throw IntentFailure.notOffline}
            return try realm.write {
                let eligible=plan(records:records,deletes:deletes)
                guard eligible.checkpointEligible else{return false}
                let owned=try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.protectedNovelIDs(realm)
                try apply(realm,eligible)
                guard current(),try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.protectedNovelIDs(realm)==owned
                else{throw IntentFailure.wrongSession}
                try acknowledge(realm)
                guard current(),try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.protectedNovelIDs(realm)==owned
                else{throw IntentFailure.wrongSession}
                return true
            }
        }
    }
    #endif

    #if DEBUG
    /// Tests the real IceCream full-push candidate path, then classifies the
    /// resulting envelopes. Never registers an observer or sends/imports a
    /// record. The app keeps its ordinary registration unchanged.
    struct IsolatedLegacyCandidateAdapter {
        let realm:Realm
        let policy:LegacyRoutingPolicy
        let sessionIsCurrent:()->Bool

        init(realm:Realm,policy:LegacyRoutingPolicy,sessionIsCurrent:@escaping ()->Bool)throws {
            guard realm.configuration.inMemoryIdentifier != nil,!realm.isInWriteTransaction else{throw IntentFailure.notOffline}
            self.realm=realm;self.policy=policy;self.sessionIsCurrent=sessionIsCurrent
        }

        func fullPushCandidates(_ target:Target,session:LegacyRoutingPolicy.Session)
          ->[(CKRecord,LegacyRoutingPolicy.Decision)] {
            guard sessionIsCurrent(),session==policy.session,policy.bootstrapped else{return []}
            switch target {
            case .person:return fullPush(RealmManualDialoguePerson.self,target:target,session:session)
            case .assignment:return fullPush(RealmManualDialogueAssignment.self,target:target,session:session)
            }
        }

        private func fullPush<T:Object & CKRecordConvertible & CKRecordRecoverable>(_ type:T.Type,target:Target,
                      session:LegacyRoutingPolicy.Session)->[(CKRecord,LegacyRoutingPolicy.Decision)] {
            let source=SyncObject<T,Object,Object,Object>(realmConfiguration:realm.configuration,type:type)
            var candidates:[(CKRecord,LegacyRoutingPolicy.Decision)]=[]
            source.pipeToEngine={ records,_ in
                candidates=records.compactMap { record in
                    guard let decision=self.classify(.outbound,target:target,id:record.recordID,record:record,session:session) else{return nil}
                    return (record,decision)
                }
            }
            source.pushLocalObjectsToCloudKit()
            return candidates
        }

        enum ImportFailure:Error,Equatable {case wrongSession,notBootstrapped,invalidPage,staleCursor,deferredManualConflict}
        struct ImportReport:Equatable {var saves=0,typedSkipped=0,alreadyCurrent=0}

        private func cursorKey(_ target:Target,session:LegacyRoutingPolicy.Session)throws->String {
            try session.journalURL(in:URL(fileURLWithPath:"/",isDirectory:true)).lastPathComponent+":"+target.rawValue
        }
        func cursor(_ target:Target,session:LegacyRoutingPolicy.Session)throws->Data? {
            guard realm.schema.objectSchema.contains(where:{$0.className==AIReviewJournalPosition.className()}) else{throw ImportFailure.invalidPage}
            return realm.object(ofType:AIReviewJournalPosition.self,forPrimaryKey:try cursorKey(target,session:session))?.cursor
        }

        /// The sandbox cursor and ordinary writes share a commit. A real
        /// legacy deletion without causal proof for an existing hand row is
        /// held rather than stripping local data or silently dropping it.
        func importPage(_ target:Target,saves:[CKRecord],deletes:[CKRecord.ID],from:Data?,next:Data,
                        session:LegacyRoutingPolicy.Session,beforeCommit:()throws->Void={})throws->ImportReport {
            guard sessionIsCurrent(),session==policy.session else{throw ImportFailure.wrongSession}
            guard policy.bootstrapped else{throw ImportFailure.notBootstrapped}
            let ids=saves.map(\.recordID)+deletes
            guard !next.isEmpty,next != from,ids.count<=500,Set(ids).count==ids.count,!realm.isInWriteTransaction,
                  realm.schema.objectSchema.contains(where:{$0.className==AIReviewJournalPosition.className()}) else{throw ImportFailure.invalidPage}
            realm.beginWrite()
            do {
                guard sessionIsCurrent() else{throw ImportFailure.wrongSession}
                guard try cursor(target,session:session)==from else{throw ImportFailure.staleCursor}
                var report=ImportReport()
                for (id,record) in saves.map({($0.recordID,Optional($0))})+deletes.map({($0,nil)}) {
                    switch classify(.inbound,target:target,id:id,record:record,session:session) {
                    case .typedOnly?:report.typedSkipped+=1
                    case .ordinaryLegacy?:
                        if let record {
                            if try importLegacySave(target,record:record){report.saves+=1}else{report.alreadyCurrent+=1}
                        } else {
                            let found=target == .person
                                ? realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id.recordName) != nil
                                : realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:id.recordName) != nil
                            guard !found else{throw ImportFailure.deferredManualConflict}
                            report.alreadyCurrent+=1
                        }
                    case .preserveHumanAtManagedSlot?:throw ImportFailure.deferredManualConflict
                    case .holdWrongSession?:throw ImportFailure.wrongSession
                    case .holdUntilBootstrap?:throw ImportFailure.notBootstrapped
                    case nil:throw ImportFailure.invalidPage
                    }
                }
                let position=AIReviewJournalPosition()
                position.id=try cursorKey(target,session:session);position.cursor=next
                realm.add(position,update:.modified)
                try beforeCommit()
                guard sessionIsCurrent() else{throw ImportFailure.wrongSession}
                try realm.commitWrite()
                return report
            } catch {
                if realm.isInWriteTransaction {realm.cancelWrite()}
                throw error
            }
        }

        private func importLegacySave(_ target:Target,record:CKRecord)throws->Bool {
            guard let novel=record["novelID"] as? String,!novel.isEmpty,
                  let modified=record["updatedDate"] as? Date,
                  let deleted=record["isDeleted"] as? Bool,!deleted else{throw ImportFailure.invalidPage}
            let id=record.recordID.recordName
            switch target {
            case .person:
                guard let name=record["name"] as? String,!name.isEmpty,let speaker=record["speakerID"] as? String else{throw ImportFailure.invalidPage}
                let live=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id)
                if let live {
                    guard live.novelID==novel else{throw ImportFailure.deferredManualConflict}
                    if live.isDeleted || live.updatedDate>=modified{return false}
                }
                let row=live ?? RealmManualDialoguePerson()
                if live==nil {row.id=id};row.novelID=novel;row.name=name;row.speakerID=speaker;row.updatedDate=modified
                if let aliases=record["aliasesJSON"] as? String {
                    _ = try CharacterAliases.decode(aliases,canonical:name);row.aliasesJSON=aliases
                }
                if let avatar=record["avatarStyleJSON"] as? String {row.avatarStyleJSON=avatar}
                if live==nil {realm.add(row)}
            case .assignment:
                guard let chapter=record["chapterNumber"] as? Int,chapter>0,
                      let hash=record["contentHash"] as? String,hash.utf8.count==64,
                      let location=record["location"] as? Int,let length=record["length"] as? Int,
                      location>=0,length>0,location<=Int.max-length,
                      let kind=record["kind"] as? String,["normal","person","speaker"].contains(kind),
                      let person=record["personID"] as? String,let speaker=record["speakerID"] as? String else{throw ImportFailure.invalidPage}
                let live=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:id)
                if let live {
                    guard live.novelID==novel,live.chapterNumber==chapter,live.contentHash==hash,
                          live.location==location,live.length==length else{throw ImportFailure.deferredManualConflict}
                    if live.isDeleted || live.updatedDate>=modified{return false}
                }
                let row=live ?? RealmManualDialogueAssignment()
                if live==nil {row.id=id};row.novelID=novel;row.chapterNumber=chapter;row.contentHash=hash
                row.location=location;row.length=length;row.kind=kind;row.personID=person;row.speakerID=speaker;row.updatedDate=modified
                if live==nil {realm.add(row)}
            }
            return true
        }

        /// No delegation into IceCream's asynchronous add/delete here: that
        /// worker has no account-lease check at its actual Realm transaction.
        func classify(_ direction:LegacyRoutingPolicy.Direction,target:Target,id:CKRecord.ID,
                      record:CKRecord?=nil,session:LegacyRoutingPolicy.Session)->LegacyRoutingPolicy.Decision? {
            guard sessionIsCurrent(),session==policy.session else{return .holdWrongSession}
            guard policy.bootstrapped else{return .holdUntilBootstrap}
            let zone=target == .person ? RealmManualDialoguePerson.zoneID:RealmManualDialogueAssignment.zoneID
            let recordType=target == .person ? RealmManualDialoguePerson.recordType:RealmManualDialogueAssignment.recordType
            guard id.zoneID==zone,let uuid=UUID(uuidString:id.recordName) else{return nil}
            if let record {
                guard record.recordID==id,record.recordType==recordType,record["id"] as? String==id.recordName else{return nil}
            }
            let key=LegacyRoutingPolicy.RowKey(target:target,id:uuid)
            let base=policy.route(direction,change:record==nil ? .delete:.save,row:key,session:session)
            guard base == .ordinaryLegacy else{return base}
            // Existing state/owner is a second hold even before a newly
            // typed ID is accounted for by the next bootstrap snapshot.
            switch target {
            case .person:
                if let row=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id.recordName),
                   !row.aiReviewState.isEmpty || !row.aiReviewOrigin.isEmpty{return .typedOnly}
            case .assignment:
                if let row=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:id.recordName),
                   !row.aiReviewState.isEmpty || !row.aiReviewOrigin.isEmpty{return .typedOnly}
                if let record,let slot=policy.legacySlotCandidate(novelID:record["novelID"] as? String,
                   chapter:record["chapterNumber"] as? Int,hash:record["contentHash"] as? String,
                   location:record["location"] as? Int,length:record["length"] as? Int) {
                    return policy.route(direction,change:.save,row:key,slot:slot,session:session)
                }
            }
            return base
        }
    }
    #endif

    struct Row: Codable, Equatable {
        let target: Target
        let id: UUID
        let novelID: String
        let name: String?
        let personID: UUID?
        let chapter: Int?
        var slot:SlotProof?=nil
        var personProof:PersonProof?=nil

        var valid: Bool {
            guard !novelID.isEmpty else { return false }
            switch target {
            case .person: return name?.isEmpty == false && personID == nil && chapter == nil && slot==nil && (personProof.map{$0.valid && $0.page.novelID==novelID} ?? true)
            case .assignment: return personProof==nil && name == nil && personID != nil && (chapter ?? 0) > 0 && (slot.map{$0.valid && $0.page.novelID==novelID && $0.page.chapter==chapter} ?? true)
            }
        }
    }

    /// A decision references the specific proposal, not just the Realm row.
    /// Confirm may carry the edited row. This bounded reducer does not implement deliberate later human deletion.
    enum Body: Codable, Equatable {
        case proposal(Row)
        case confirm(proposalID: UUID, edited: Row)
        case reject(proposalID: UUID)
        case rejectVerifiedDialogue(proposalID: UUID, receiptID: UUID, slot: SlotProof)
        case phaseReceipt(novelID: String, chapter: Int, proposalIDs: [UUID])
        case verifiedPhaseReceipt(page: PageProof, mode: AIAnalysisMode, proposalIDs:[UUID])
        case humanClear(slot: SlotProof)
    }

    struct Operation: Codable, Equatable {
        let id: UUID
        let body: Body

        var schemaVersion:Int {
            switch body {
            case .verifiedPhaseReceipt,.humanClear,.rejectVerifiedDialogue:return 2
            case .proposal(let row),.confirm(_,let row):return row.slot==nil && row.personProof==nil ? 1:2
            default:return 1
            }
        }
        var valid: Bool {
            switch body {
            case .proposal(let row): return row.valid
            case let .confirm(proposalID, row): return proposalID != id && row.valid
            case .reject(let proposalID): return proposalID != id
            case let .rejectVerifiedDialogue(proposalID,receiptID,slot):return proposalID != id && receiptID != id && proposalID != receiptID && slot.valid
            case let .phaseReceipt(novelID, chapter, ids):
                return !novelID.isEmpty && chapter > 0 && !ids.contains(id) && Set(ids).count == ids.count
            case let .verifiedPhaseReceipt(page, _, ids):
                return page.valid && ids.count<=2048 && !ids.contains(id) && Set(ids).count==ids.count
            case let .humanClear(slot):return slot.valid
            }
        }
    }

    static func encode(_ operation: Operation) throws -> CKRecord {
        guard operation.valid else { throw Invalid.operation }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(operation)
        guard payload.count <= payloadLimit else { throw Invalid.envelope }
        let id = CKRecord.ID(recordName: operation.id.uuidString, zoneID: zoneID)
        let record = CKRecord(recordType: recordType, recordID: id)
        record["schemaVersion"] = NSNumber(value: operation.schemaVersion)
        record["payload"] = payload as NSData
        return record
    }

    /// AI review writes are append-only saves; even rejecting every
    /// proposal has no physical CKRecord deletions.
    static func outbound(_ operations: [Operation]) throws -> (saves: [CKRecord], deletions: [CKRecord.ID]) {
        (try operations.map(encode), [])
    }

    static func decode(_ record: CKRecord) throws -> Operation {
        guard record.recordType == recordType, record.recordID.zoneID == zoneID,
              let version = record["schemaVersion"] as? NSNumber,
              let payload = record["payload"] as? Data, payload.count <= payloadLimit,
              let operation = try? JSONDecoder().decode(Operation.self, from: payload),
              record.recordID.recordName == operation.id.uuidString,
              version == NSNumber(value:operation.schemaVersion) else { throw Invalid.envelope }
        guard operation.valid else { throw Invalid.operation }
        return operation
    }

    enum ProjectionFailure:Error,Equatable {
        case competingReceipts,notOffline,incomplete,missingPage,stalePage,unresolvedConflict}

    enum Disposition: Equatable { case pending, confirmed, rejected }

    struct Projection: Equatable {
        let row: Row
        let disposition: Disposition
        var playable: Bool { disposition != .rejected }
    }

    struct ReplayIssue:Equatable {
        let itemID:UUID
        let reason:ProjectionFailure
    }
    struct ReceiptConflict:Equatable {
        let page:PageProof
        let phase:AIAnalysisMode
        let receiptIDs:[UUID]
    }
    struct ReplayReport:Equatable {
        var checkedClearPages=0
        var checkedReceipts=0
        var deferred:[ReplayIssue]=[]
        var receiptConflicts:[ReceiptConflict]=[]
    }

    struct Reducer {
        private struct PhaseKey:Hashable {
            let page:PageProof
            let phase:AIAnalysisMode
        }
        private var byID: [UUID: Operation] = [:]
        private var phaseReceipts:[PhaseKey:Set<UUID>]=[:]

        private func hasCompetingReceipt(_ page:PageProof,phase:AIAnalysisMode)->Bool {
            (phaseReceipts[.init(page:page,phase:phase)]?.count ?? 0)>1
        }
        private func receiptConflicts()->[ReceiptConflict] {
            phaseReceipts.compactMap { key,ids -> ReceiptConflict? in
                guard ids.count>1 else{return nil}
                return .init(page:key.page,phase:key.phase,receiptIDs:ids.sorted{$0.uuidString<$1.uuidString})
            }.sorted{$0.receiptIDs[0].uuidString<$1.receiptIDs[0].uuidString}
        }

        /// Future caller must durably store the event before advancing a cloud checkpoint.
        mutating func ingest(_ record: CKRecord) throws {
            let operation = try decode(record)
            if let previous = byID[operation.id] {
                guard previous == operation else { throw Invalid.reusedID }
            } else {
                byID[operation.id] = operation
                if case .verifiedPhaseReceipt(let page,let phase,_)=operation.body {
                    phaseReceipts[.init(page:page,phase:phase),default:[]].insert(operation.id)
                }
            }
        }

        func projection(of proposalID: UUID) -> Projection? {
            guard case .proposal(let row)? = byID[proposalID]?.body else { return nil }
            let winners = byID.values.compactMap { operation -> (UUID, Row)? in
                guard case .confirm(let reference, let edit) = operation.body,
                      reference == proposalID, edit.target == row.target, edit.id == row.id, edit.novelID == row.novelID,
                      edit.chapter == row.chapter, edit.slot == row.slot, edit.personProof == row.personProof else { return nil }
                return (operation.id, edit)
            }
            // Tie-break for multiple concurrent confirms is deterministic, not a recency assertion.
            if let winner = winners.max(by: { $0.0.uuidString < $1.0.uuidString }) {
                return Projection(row: winner.1, disposition: .confirmed)
            }
            let rejected = byID.values.contains { operation in
                // The legacy decision format cannot decline a typed v2 row.
                if operation.body == .reject(proposalID:proposalID) {return row.slot==nil && row.personProof==nil}
                guard case let .rejectVerifiedDialogue(reference,receiptID,slot)=operation.body,
                      reference==proposalID,row.target == .assignment,row.slot==slot,
                      case .verifiedPhaseReceipt(let page,.dialogue,let members)?=byID[receiptID]?.body else{return false}
                return page==slot.page && members.contains(proposalID)
            }
            return Projection(row: row, disposition: rejected ? .rejected : .pending)
        }

        fileprivate func originalDialogueProposal(_ proposalID:UUID)->Row? {
            guard case .proposal(let row)?=byID[proposalID]?.body,row.target == .assignment,row.slot != nil else{return nil}
            return row
        }

        fileprivate func validatesPendingDialogueProposal(_ edit:Row,proposalID:UUID,receiptID:UUID,realm:Realm)throws->Bool {
            guard let slot=edit.slot,edit.target == .assignment,
                  case .proposal(let original)?=byID[proposalID]?.body,original==edit,
                  projection(of:proposalID)?.disposition == .pending,
                  case .verifiedPhaseReceipt(let page,.dialogue,let members)?=byID[receiptID]?.body,
                  page==slot.page,members.contains(proposalID),!hasCompetingReceipt(page,phase:.dialogue) else{return false}
            return try currentRanges(page,realm:realm).contains(NSRange(location:slot.location,length:slot.length))
        }

        fileprivate func validatesPendingPersonProposal(_ edit:Row,proposalID:UUID,receiptID:UUID,realm:Realm)throws->Bool {
            guard edit.target == .person,let proof=edit.personProof,let name=edit.name,
                  case .proposal(let original)?=byID[proposalID]?.body,original==edit,
                  projection(of:proposalID)?.disposition == .pending,
                  case .verifiedPhaseReceipt(let page,.people,let members)?=byID[receiptID]?.body,
                  page==proof.page,members.contains(proposalID),!hasCompetingReceipt(page,phase:.people),
                  (try? CharacterAliases.name(name))==name,proof.evidence.contains(name) else{return false}
            let (story,_)=try currentStory(page,realm:realm)
            return story.content.range(of:proof.evidence,options:.literal) != nil
        }

        func receiptIsComplete(_ receiptID: UUID) -> Bool {
            guard case .phaseReceipt(let novelID, let chapter, let ids)? = byID[receiptID]?.body else { return false }
            return ids.allSatisfy { id in
                guard case .proposal(let row)? = byID[id]?.body, row.novelID == novelID else { return false }
                return row.chapter == nil || row.chapter == chapter
            }
        }

        private func currentStory(_ page:PageProof,realm:Realm)throws->(Story,DialogueDetectionRule) {
            guard let story=DialogueRuleStore.persistedStory(realm:realm,novelID:page.novelID,chapter:page.chapter) else{throw ProjectionFailure.missingPage}
            guard ManualDialogueDetector.hash(story.content)==page.contentHash,
                  let rule=DialogueRuleStore.configured(realm:realm,novelID:page.novelID),rule.rawValue==page.ruleIdentity else{throw ProjectionFailure.stalePage}
            return (story,rule)
        }
        private func currentRanges(_ page:PageProof,realm:Realm)throws->Set<NSRange> {
            let (story,rule)=try currentStory(page,realm:realm)
            return Set(ManualDialogueDetector.candidates(story.content,rule:rule).map(\.range))
        }

        /// Initial cross-device person projection carries only canonical name
        /// and an exact bounded quote. Voice/avatar settings are not inferred
        /// from the packet and cannot overwrite ordinary user settings.
        func applyVerifiedPeople(_ receiptID:UUID,realm:Realm)throws {
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw ProjectionFailure.notOffline}
            guard case .verifiedPhaseReceipt(let page,.people,let ids)?=byID[receiptID]?.body else{throw ProjectionFailure.incomplete}
            guard !hasCompetingReceipt(page,phase:.people) else{throw ProjectionFailure.competingReceipts}
            let (story,_)=try currentStory(page,realm:realm)
            let key=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.people)
            if let before=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:key) {
                guard before.runID==receiptID.uuidString else{throw ProjectionFailure.unresolvedConflict}
                if before.disposition != "pending" {return}
            }
            let present=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != %@",page.novelID,"rejected")
            var cast=try present.map{row in
                AIAnalysisPerson(id:row.id,name:row.name,speakerID:row.speakerID,aliases:try CharacterAliases.decode(row.aliasesJSON,canonical:row.name))
            }
            var memberIDs=Set<String>(),seen=Set<String>()
            var changes:[(RealmManualDialoguePerson,String,String)]=[]
            var evidence:[AIBatchExistingDetection]=[]
            for id in ids {
                guard case .proposal(let original)?=byID[id]?.body,original.target == .person,
                      let proof=original.personProof,proof.page==page,let originalName=original.name,
                      let result=projection(of:id),let name=result.row.name else{throw ProjectionFailure.incomplete}
                let rowID=original.id.uuidString
                guard seen.insert(rowID).inserted,(try? CharacterAliases.name(originalName))==originalName,
                      (try? CharacterAliases.name(name))==name,proof.evidence.contains(originalName),
                      story.content.range(of:proof.evidence,options:.literal) != nil else{throw ProjectionFailure.stalePage}
                let existing=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:rowID)
                if let existing {
                    guard existing.novelID==page.novelID,!existing.isDeleted,existing.aiReviewOrigin==id.uuidString else{throw ProjectionFailure.unresolvedConflict}
                    if existing.aiReviewState.isEmpty {
                        // Preserve a local human edit, even if an older remote decision is replayed.
                        memberIDs.insert(rowID)
                        evidence.append(.init(personID:rowID,name:originalName,evidence:proof.evidence,recommendation:nil,reason:nil))
                        continue
                    }
                }
                if result.disposition == .rejected {
                    if let existing,existing.aiReviewState=="pending" {
                        guard realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND personID = %@ AND isDeleted = false AND aiReviewState != %@",page.novelID,rowID,"rejected").isEmpty else{throw ProjectionFailure.unresolvedConflict}
                        changes.append((existing,"rejected",existing.name))
                    }
                    continue
                }
                guard existing?.aiReviewState != "rejected" || result.disposition == .confirmed,
                      AIPersonMatching.exact(name,in:cast.filter{$0.id != rowID}).isEmpty else{throw ProjectionFailure.unresolvedConflict}
                let row=existing ?? RealmManualDialoguePerson()
                if existing==nil {row.id=rowID;row.novelID=page.novelID;row.aiReviewOrigin=id.uuidString}
                changes.append((row,result.disposition == .confirmed ? "":"pending",name))
                cast.removeAll{$0.id==rowID};cast.append(.init(id:rowID,name:name,speakerID:row.speakerID))
                memberIDs.insert(rowID)
                evidence.append(.init(personID:rowID,name:originalName,evidence:proof.evidence,recommendation:nil,reason:nil))
            }
            for (row,state,name) in changes {
                row.name=name;row.aiReviewState=state
                if row.realm==nil {realm.add(row)}
            }
            let receipt=RealmManualDialogueAIPhaseReceipt()
            receipt.id=key;receipt.runID=receiptID.uuidString;receipt.novelID=page.novelID
            receipt.chapter=page.chapter;receipt.ruleIdentity=page.ruleIdentity;receipt.contentHash=page.contentHash
            receipt.phase=AIAnalysisMode.people.rawValue
            let encoder=JSONEncoder()
            receipt.personIDsJSON=String(decoding:try encoder.encode(memberIDs.sorted()),as:UTF8.self)
            receipt.evidenceJSON=String(decoding:try encoder.encode(evidence),as:UTF8.self)
            realm.add(receipt,update:.modified)
        }

        /// A human clear suppresses proposals, not ordinary assignments.
        /// Call on replay even when a receipt was already projected earlier.
        func applyVerifiedHumanClears(_ page:PageProof,realm:Realm,onlyClearID:UUID?=nil)throws {
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw ProjectionFailure.notOffline}
            let proofs=byID.values.compactMap{operation -> SlotProof? in
                guard (onlyClearID==nil || onlyClearID==operation.id),case .humanClear(let proof)=operation.body,proof.page==page else{return nil}
                return proof
            }
            guard !proofs.isEmpty else{return}
            let current=try currentRanges(page,realm:realm)
            let cleared=Set(proofs.map{NSRange(location:$0.location,length:$0.length)})
            guard cleared.isSubset(of:current) else{throw ProjectionFailure.stalePage}
            for range in cleared {
                AIAnalysisRealmStore.protectAutoRange(realm:realm,novelID:page.novelID,chapter:page.chapter,hash:page.contentHash,range:range)
            }
            let pending=realm.objects(RealmManualDialogueAssignment.self).filter(
                "novelID = %@ AND chapterNumber = %@ AND contentHash = %@ AND isDeleted = false AND aiReviewState = %@",
                page.novelID,page.chapter,page.contentHash,"pending")
            var withheld=Set<String>()
            for row in Array(pending) {
                let range=NSRange(location:row.location,length:row.length)
                guard cleared.contains(range),let proposalID=UUID(uuidString:row.aiReviewOrigin),
                      case .proposal(let original)?=byID[proposalID]?.body,
                      original.id.uuidString==row.id,let slot=original.slot,
                      slot.page==page,slot.location==row.location,slot.length==row.length else{continue}
                row.aiReviewState="rejected"
                withheld.insert(row.id)
            }
            if !withheld.isEmpty {
                let key=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
                if let receipt=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:key),
                   let receiptID=UUID(uuidString:receipt.runID),
                   case .verifiedPhaseReceipt(let recorded,.dialogue,_)?=byID[receiptID]?.body,
                   recorded==page,receipt.disposition=="pending" {
                    let old=try JSONDecoder().decode([String].self,from:Data(receipt.assignmentIDsJSON.utf8))
                    let remaining=old.filter{!withheld.contains($0)}
                    let owners:[String:String]=receipt.projectedAssignmentOwnersJSON.isEmpty ? [:]:try JSONDecoder().decode([String:String].self,from:Data(receipt.projectedAssignmentOwnersJSON.utf8))
                    let remainingSet=Set(remaining)
                    let people=remaining.compactMap{realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:$0)?.personID}
                    let encoder=JSONEncoder()
                    receipt.assignmentIDsJSON=String(decoding:try encoder.encode(remaining.sorted()),as:UTF8.self)
                    receipt.projectedAssignmentOwnersJSON=String(decoding:try encoder.encode(owners.filter{remainingSet.contains($0.key)}),as:UTF8.self)
                    receipt.personIDsJSON=String(decoding:try encoder.encode(Array(Set(people)).sorted()),as:UTF8.self)
                }
            }
        }

        /// An incomplete or old-format receipt is never sufficient proof
        /// that results can be put in the ordinary reading database.
        func applyVerifiedDialogue(_ receiptID:UUID, realm:Realm)throws {
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw ProjectionFailure.notOffline}
            guard case .verifiedPhaseReceipt(let page,.dialogue,let ids)?=byID[receiptID]?.body else{throw ProjectionFailure.incomplete}
            guard !hasCompetingReceipt(page,phase:.dialogue) else{throw ProjectionFailure.competingReceipts}
            let ranges=try currentRanges(page,realm:realm)
            try applyVerifiedHumanClears(page,realm:realm)
            let receiptKey=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
            if let prior=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptKey) {
                guard prior.runID==receiptID.uuidString else{throw ProjectionFailure.unresolvedConflict}
                if prior.disposition != "pending" {return}
            }
            let active=realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND chapterNumber = %@ AND contentHash = %@ AND isDeleted = false AND aiReviewState != %@",page.novelID,page.chapter,page.contentHash,"rejected")
            var seen=Set<NSRange>(),people:[String]=[],members:[String]=[],changes:[(RealmManualDialogueAssignment,String,String)]=[],owners:[String:String]=[:]
            for id in ids {
                guard let projection=projection(of:id),projection.row.target == .assignment,
                      let slot=projection.row.slot,slot.page==page else{throw ProjectionFailure.incomplete}
                let range=NSRange(location:slot.location,length:slot.length)
                guard ranges.contains(range),seen.insert(range).inserted else{throw ProjectionFailure.stalePage}
                let guardID=AIAnalysisRealmStore.autoGuardID(novelID:page.novelID,chapter:page.chapter,hash:page.contentHash,range:range)
                if realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:guardID) != nil {continue}
                let rowID=projection.row.id.uuidString
                if let existing=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID) {
                    guard existing.novelID==page.novelID,existing.chapterNumber==page.chapter,
                          existing.contentHash==page.contentHash,existing.location==range.location,
                          existing.length==range.length else{throw ProjectionFailure.unresolvedConflict}
                    guard !existing.isDeleted else{continue}
                    guard existing.aiReviewState=="pending" || existing.aiReviewState=="rejected" else{
                        if existing.aiReviewOrigin==id.uuidString {members.append(existing.id);people.append(existing.personID);owners[existing.id]=id.uuidString}
                        continue
                    }
                    guard existing.aiReviewOrigin==id.uuidString else{throw ProjectionFailure.unresolvedConflict}
                }
                let neighbors=active.filter("location = %@ AND length = %@ AND id != %@",range.location,range.length,rowID)
                if neighbors.contains(where:{$0.aiReviewState.isEmpty}) {continue}
                guard neighbors.isEmpty else{throw ProjectionFailure.unresolvedConflict}
                let existing=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID)
                if existing?.aiReviewState=="rejected" && projection.disposition == .pending {throw ProjectionFailure.unresolvedConflict}
                if projection.disposition == .rejected {
                    if let existing,existing.aiReviewState=="pending" {changes.append((existing,"rejected",existing.personID))}
                    continue
                }
                guard let personID=projection.row.personID?.uuidString,
                      let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
                      person.novelID==page.novelID,!person.isDeleted,person.aiReviewState != "rejected" else{throw ProjectionFailure.incomplete}
                let row=existing ?? RealmManualDialogueAssignment()
                if existing==nil {
                    row.id=rowID;row.novelID=page.novelID;row.chapterNumber=page.chapter;row.contentHash=page.contentHash
                    row.location=range.location;row.length=range.length;row.kind="person";row.aiReviewOrigin=id.uuidString
                }
                changes.append((row,projection.disposition == .confirmed ? "":"pending",personID))
                people.append(personID);members.append(rowID);owners[rowID]=id.uuidString
            }
            for (row,state,person) in changes {
                row.aiReviewState=state;row.personID=person
                if row.realm==nil {realm.add(row)}
            }
            let receipt=RealmManualDialogueAIPhaseReceipt()
            receipt.id=receiptKey;receipt.runID=receiptID.uuidString;receipt.novelID=page.novelID
            receipt.chapter=page.chapter;receipt.contentHash=page.contentHash;receipt.ruleIdentity=page.ruleIdentity
            receipt.phase=AIAnalysisMode.dialogue.rawValue
            let encoder=JSONEncoder()
            receipt.personIDsJSON=String(decoding:try encoder.encode(Array(Set(people)).sorted()),as:UTF8.self)
            receipt.assignmentIDsJSON=String(decoding:try encoder.encode(members.sorted()),as:UTF8.self)
            receipt.projectedAssignmentOwnersJSON=String(decoding:try encoder.encode(owners),as:UTF8.self)
            realm.add(receipt,update:.modified)
        }

        /// The transport cursor only says the envelopes are durable. It
        /// does not attest that the app has materialized them. Replay from
        /// the journal on startup and after chapter/person arrival; advance
        /// no application watermark. Each proof has its own transaction.
        func replayIntoIsolatedRealm(_ realm:Realm)throws->ReplayReport {
            guard realm.configuration.inMemoryIdentifier != nil,!realm.isInWriteTransaction else{throw ProjectionFailure.notOffline}
            let ordered=byID.values.sorted{$0.id.uuidString<$1.id.uuidString}
            var report=ReplayReport(),checkedPages:[PageProof]=[]
            report.receiptConflicts=receiptConflicts()
            for record in ordered {
                guard case .humanClear(let slot)=record.body,!checkedPages.contains(slot.page) else{continue}
                checkedPages.append(slot.page)
                do{
                    try realm.write{try applyVerifiedHumanClears(slot.page,realm:realm)}
                    report.checkedClearPages += 1
                }catch let issue as ProjectionFailure {report.deferred.append(.init(itemID:record.id,reason:issue))}
            }
            for mode in [AIAnalysisMode.people,.dialogue] {
                for record in ordered {
                    guard case .verifiedPhaseReceipt(_,let phase,_)=record.body,phase==mode else{continue}
                    do{
                        try realm.write{
                            switch mode {
                            case .people:try applyVerifiedPeople(record.id,realm:realm)
                            case .dialogue:try applyVerifiedDialogue(record.id,realm:realm)
                            }
                        }
                        report.checkedReceipts += 1
                    }catch let issue as ProjectionFailure {report.deferred.append(.init(itemID:record.id,reason:issue))}
                }
            }
            return report
        }

        fileprivate func bootstrapClaims()throws->LegacyRoutingPolicy.Claims {
            var result=LegacyRoutingPolicy.Claims()
            for operation in byID.values {
                switch operation.body {
                case .proposal(let row):
                    guard row.slot != nil || row.personProof != nil else{continue}
                    result.rows.insert(.init(target:row.target,id:row.id))
                    if let slot=row.slot,!result.slots.contains(slot){result.slots.append(slot)}
                case .humanClear(let slot):
                    if !result.slots.contains(slot){result.slots.append(slot)}
                case .verifiedPhaseReceipt(let page,let phase,let ids):
                    for id in ids {
                        guard case .proposal(let row)?=byID[id]?.body,
                              phase == .people ? (row.target == .person && row.personProof?.page==page)
                                               : (row.target == .assignment && row.slot?.page==page)
                        else{throw IsolatedBootstrapGate.Failure.incompleteGraph}
                    }
                default:break
                }
            }
            return result
        }

        /// A legacy snapshot has no disposition or causal metadata. Do not
        /// consume it as a newer edit for a row already managed by this reducer.
        /// Call only after bootstrap has loaded the authoritative operation zone.
        func permitsLegacyProjection(for target: Target, rowID: UUID, novelID: String) -> Bool {
            !byID.values.contains {
                guard case .proposal(let row) = $0.body else { return false }
                return row.target == target && row.id == rowID && row.novelID == novelID
            }
        }
    }
}

// Deliberately excluded from the app's default Realm schema. The prototype
// opens a separate, explicitly configured Realm; no existing stores migrate.
final class AIReviewJournalEntry: Object {
    @objc dynamic var id = ""
    override class func primaryKey() -> String? { "id" }
    @objc dynamic var envelope = Data()
    @objc dynamic var sentOrReceived = false
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

final class AIReviewJournalPosition: Object {
    @objc dynamic var id = ""
    override class func primaryKey() -> String? { "id" }
    @objc dynamic var cursor: Data?
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
}

extension AIReviewCloudBoundary {
    enum IntentFailure:Error,Equatable {case wrongSession,notOffline,scope,invalidStoredIntent}
    enum IsolatedOutboundIntent {
        private static func namespace(_ session:LegacyRoutingPolicy.Session)throws->String {
            try session.journalURL(in:URL(fileURLWithPath:"/",isDirectory:true)).lastPathComponent
        }

        /// The caller supplies the stable ID for one explicit local action.
        /// Aborting its app write also rolls back the guard and the intent.
        static func stageHumanClear(_ operation:Operation,known:Reducer,realm:Realm,
                                    captured:LegacyRoutingPolicy.Session,active:LegacyRoutingPolicy.Session)throws {
            guard captured==active else{throw IntentFailure.wrongSession}
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw IntentFailure.notOffline}
            guard case .humanClear(let slot)=operation.body,operation.valid else{throw IntentFailure.invalidStoredIntent}
            let scope=try namespace(active),key=scope+":"+operation.id.uuidString
            if let prior=realm.object(ofType:RealmManualDialogueAIOutboundIntent.self,forPrimaryKey:key) {
                guard try JSONDecoder().decode(Operation.self,from:prior.payload)==operation else{throw Invalid.reusedID}
                return
            }
            var reducer=known
            try reducer.ingest(encode(operation))
            try reducer.applyVerifiedHumanClears(slot.page,realm:realm,onlyClearID:operation.id)
            let intent=RealmManualDialogueAIOutboundIntent()
            intent.id=key;intent.namespace=scope;intent.payload=try JSONEncoder().encode(operation)
            realm.add(intent)
        }

        static var isolatedClearEnabled:Bool {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }

        /// Calls the same primitive as the editor, but only a synthetic app
        /// Realm can supply the per-selection intent sink.
        static func clearSelected(realm:Realm,page:PageProof,ranges:[NSRange],ids:[NSRange:UUID],
                                  known:Reducer,captured:LegacyRoutingPolicy.Session,active:LegacyRoutingPolicy.Session)throws {
            #if DEBUG
            guard captured==active else{throw IntentFailure.wrongSession}
            guard realm.configuration.inMemoryIdentifier != nil,realm.isInWriteTransaction else{throw IntentFailure.notOffline}
            guard !ranges.isEmpty,Set(ranges).count==ranges.count,Set(ranges)==Set(ids.keys),Set(ids.values).count==ids.count else{throw IntentFailure.invalidStoredIntent}
            let scope=try namespace(active)
            var fresh:[NSRange]=[],events:[NSRange:Operation]=[:]
            for range in ranges {
                guard let id=ids[range] else{throw IntentFailure.invalidStoredIntent}
                let event=Operation(id:id,body:.humanClear(slot:.init(page:page,location:range.location,length:range.length)))
                guard event.valid else{throw IntentFailure.invalidStoredIntent}
                if let saved=realm.object(ofType:RealmManualDialogueAIOutboundIntent.self,forPrimaryKey:scope+":"+id.uuidString) {
                    guard try JSONDecoder().decode(Operation.self,from:saved.payload)==event else{throw Invalid.reusedID}
                    continue // A new hand edit after the original clear belongs to the user.
                }
                fresh.append(range);events[range]=event
            }
            guard !fresh.isEmpty else{return}
            try ManualDialogueStore.clearDialogueRanges(realm:realm,novelID:page.novelID,chapter:page.chapter,hash:page.contentHash,ranges:fresh){range in
                guard let event=events[range] else{throw IntentFailure.invalidStoredIntent}
                try stageHumanClear(event,known:known,realm:realm,captured:captured,active:active)
            }
            #else
            throw IntentFailure.notOffline
            #endif
        }

        /// Confirm exactly one imported, unchanged dialogue with an already
        /// confirmed person. A dialogue decision must not settle the page or
        /// silently agree to a separate person proposal.
        static func confirmImportedDialogue(_ operation:Operation,receiptID:UUID,known:Reducer,realm:Realm,
                                            captured:LegacyRoutingPolicy.Session,active:LegacyRoutingPolicy.Session)throws {
            #if DEBUG
            guard captured==active else{throw IntentFailure.wrongSession}
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw IntentFailure.notOffline}
            guard case .confirm(let proposalID,let edit)=operation.body,operation.valid,edit.target == .assignment,
                  let slot=edit.slot,let personID=edit.personID?.uuidString else{throw IntentFailure.invalidStoredIntent}
            let scope=try namespace(active),key=scope+":"+operation.id.uuidString
            if let prior=realm.object(ofType:RealmManualDialogueAIOutboundIntent.self,forPrimaryKey:key) {
                guard try JSONDecoder().decode(Operation.self,from:prior.payload)==operation else{throw Invalid.reusedID}
                return
            }
            let row=try ownedPendingDialogue(edit:edit,proposalID:proposalID,receiptID:receiptID,slot:slot,personID:personID,known:known,realm:realm)
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
                  person.novelID==slot.page.novelID,person.aiReviewState.isEmpty,!person.isDeleted else{throw IntentFailure.invalidStoredIntent}
            // Validate the operation's wire size and check against an existing
            // journal operation ID prior to mutating either object.
            var check=known
            try check.ingest(encode(operation))
            let intent=RealmManualDialogueAIOutboundIntent()
            intent.id=key;intent.namespace=scope;intent.payload=try JSONEncoder().encode(operation)
            row.aiReviewState=""
            realm.add(intent)
            #else
            throw IntentFailure.notOffline
            #endif
        }

        static func rejectImportedDialogue(_ operation:Operation,known:Reducer,realm:Realm,
                                           captured:LegacyRoutingPolicy.Session,active:LegacyRoutingPolicy.Session)throws {
            #if DEBUG
            guard captured==active else{throw IntentFailure.wrongSession}
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw IntentFailure.notOffline}
            guard case let .rejectVerifiedDialogue(proposalID,receiptID,slot)=operation.body,operation.valid else{throw IntentFailure.invalidStoredIntent}
            let scope=try namespace(active),key=scope+":"+operation.id.uuidString
            if let prior=realm.object(ofType:RealmManualDialogueAIOutboundIntent.self,forPrimaryKey:key) {
                guard try JSONDecoder().decode(Operation.self,from:prior.payload)==operation else{throw Invalid.reusedID}
                return
            }
            guard let edit=known.originalDialogueProposal(proposalID),edit.slot==slot,let personID=edit.personID?.uuidString else{throw IntentFailure.invalidStoredIntent}
            let row=try ownedPendingDialogue(edit:edit,proposalID:proposalID,receiptID:receiptID,slot:slot,personID:personID,known:known,realm:realm)
            var check=known
            try check.ingest(encode(operation))
            let intent=RealmManualDialogueAIOutboundIntent()
            intent.id=key;intent.namespace=scope;intent.payload=try JSONEncoder().encode(operation)
            row.aiReviewState="rejected"
            realm.add(intent)
            #else
            throw IntentFailure.notOffline
            #endif
        }

        fileprivate static func ownedPendingDialogue(edit:Row,proposalID:UUID,receiptID:UUID,slot:SlotProof,personID:String,
                                                 known:Reducer,realm:Realm)throws->RealmManualDialogueAssignment {
            let page=slot.page,range=NSRange(location:slot.location,length:slot.length)
            let phaseID=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
            let rowID=edit.id.uuidString
            guard try known.validatesPendingDialogueProposal(edit,proposalID:proposalID,receiptID:receiptID,realm:realm),
                  let receipt=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:phaseID),
                  receipt.runID==receiptID.uuidString,receipt.disposition=="pending",
                  try JSONDecoder().decode([String].self,from:Data(receipt.assignmentIDsJSON.utf8)).contains(rowID),
                  try JSONDecoder().decode([String:String].self,from:Data(receipt.projectedAssignmentOwnersJSON.utf8))[rowID]==proposalID.uuidString,
                  let row=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:rowID),
                  row.novelID==page.novelID,row.chapterNumber==page.chapter,row.contentHash==page.contentHash,
                  row.location==slot.location,row.length==slot.length,row.kind=="person",row.personID==personID,
                  row.aiReviewState=="pending",row.aiReviewOrigin==proposalID.uuidString,!row.isDeleted,
                  realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:AIAnalysisRealmStore.autoGuardID(novelID:page.novelID,chapter:page.chapter,hash:page.contentHash,range:range))==nil,
                  realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND chapterNumber = %@ AND contentHash = %@ AND location = %@ AND length = %@ AND isDeleted = false AND aiReviewState != %@ AND id != %@",page.novelID,page.chapter,page.contentHash,slot.location,slot.length,"rejected",rowID).isEmpty
            else{throw IntentFailure.invalidStoredIntent}
            return row
        }

        /// Confirm one exact imported person without exporting or changing
        /// locally stored aliases, voice/avatar settings, or dependent assignments.
        static func confirmImportedPerson(_ operation:Operation,receiptID:UUID,known:Reducer,realm:Realm,
                                          captured:LegacyRoutingPolicy.Session,active:LegacyRoutingPolicy.Session)throws {
            #if DEBUG
            guard captured==active else{throw IntentFailure.wrongSession}
            guard realm.isInWriteTransaction,realm.configuration.inMemoryIdentifier != nil else{throw IntentFailure.notOffline}
            guard case let .confirm(proposalID,edit)=operation.body,operation.valid,edit.target == .person,
                  let proof=edit.personProof,let name=edit.name else{throw IntentFailure.invalidStoredIntent}
            let scope=try namespace(active),key=scope+":"+operation.id.uuidString
            if let prior=realm.object(ofType:RealmManualDialogueAIOutboundIntent.self,forPrimaryKey:key) {
                guard try JSONDecoder().decode(Operation.self,from:prior.payload)==operation else{throw Invalid.reusedID}
                return
            }
            let page=proof.page,rowID=edit.id.uuidString
            let phaseID=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.people)
            guard try known.validatesPendingPersonProposal(edit,proposalID:proposalID,receiptID:receiptID,realm:realm),
                  let receipt=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:phaseID),
                  receipt.runID==receiptID.uuidString,receipt.disposition=="pending",
                  try JSONDecoder().decode([String].self,from:Data(receipt.personIDsJSON.utf8)).contains(rowID),
                  let row=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:rowID),
                  row.novelID==page.novelID,row.name==name,row.aiReviewState=="pending",
                  row.aiReviewOrigin==proposalID.uuidString,!row.isDeleted else{throw IntentFailure.invalidStoredIntent}
            var check=known
            try check.ingest(encode(operation))
            let intent=RealmManualDialogueAIOutboundIntent()
            intent.id=key;intent.namespace=scope;intent.payload=try JSONEncoder().encode(operation)
            row.aiReviewState=""
            realm.add(intent)
            #else
            throw IntentFailure.notOffline
            #endif
        }

        private static func supports(_ operation:Operation)->Bool {
            switch operation.body {
            case .humanClear,.rejectVerifiedDialogue:return true
            case .confirm(_,let row):return (row.target == .assignment && row.slot != nil) || (row.target == .person && row.personProof != nil)
            default:return false
            }
        }

        /// Separate Realm commits: journal first, app checkpoint second. A
        /// crash between them repeats the same operation ID, never a new send.
        static func transfer(app:Realm,journal:Journal,directory:URL,captured:LegacyRoutingPolicy.Session,
                             active:()->LegacyRoutingPolicy.Session,afterJournalCommit:()throws->Void={})throws->Int {
            guard captured==active() else{throw IntentFailure.wrongSession}
            guard app.configuration.inMemoryIdentifier != nil,!app.isInWriteTransaction else{throw IntentFailure.notOffline}
            let expected=try captured.journalURL(in:directory).standardizedFileURL
            guard journal.realm.configuration.fileURL?.standardizedFileURL==expected else{throw IntentFailure.scope}
            let scope=try namespace(captured)
            let source=Array(app.objects(RealmManualDialogueAIOutboundIntent.self)
                .filter("namespace = %@ AND transferred = false",scope).sorted(byKeyPath:"id").prefix(50))
            guard !source.isEmpty else{return 0}
            let operations=try source.map{row -> Operation in
                let value=try JSONDecoder().decode(Operation.self,from:row.payload)
                guard value.valid,row.id==scope+":"+value.id.uuidString,supports(value) else{throw IntentFailure.invalidStoredIntent}
                return value
            }
            try journal.enqueue(operations)
            try afterJournalCommit()
            guard captured==active() else{throw IntentFailure.wrongSession}
            try app.write{for row in source{row.transferred=true}}
            return source.count
        }
    }

    /// Disabled prototype. A runner must independently verify deployment
    /// identity and compatible-client policy; a cursor alone is not evidence.
    struct IsolatedBootstrapGate {
        enum Failure:Error,Equatable {case notOffline,wrongLease,version,scope,partial,invalidChain,incompleteGraph}
        struct VersionPolicy:Equatable {
            let deploymentSchema:Int
            let minimumClient:Int
            let localClient:Int
            let allWritersCompatible:Bool
            var allows:Bool {deploymentSchema==2 && minimumClient>=2 && localClient>=minimumClient && allWritersCompatible}
        }
        fileprivate struct Checkpoint:Codable {
            let generation:UUID
            let cursor:Data
            let moreComing:Bool
        }
        private struct Ready {
            let reducer:Reducer
            let policy:LegacyRoutingPolicy
            let cursor:Data
        }
        let session:LegacyRoutingPolicy.Session
        let policy:VersionPolicy
        let journal:Journal
        let activeSession:()->LegacyRoutingPolicy.Session
        let activePolicy:()->VersionPolicy

        init(journal:Journal,directory:URL,session:LegacyRoutingPolicy.Session,policy:VersionPolicy,
             activeSession:@escaping ()->LegacyRoutingPolicy.Session,activePolicy:@escaping ()->VersionPolicy)throws {
            #if DEBUG
            guard journal.realm.configuration.fileURL?.standardizedFileURL == (try session.journalURL(in:directory).standardizedFileURL)
            else{throw Failure.scope}
            self.journal=journal;self.session=session;self.policy=policy;self.activeSession=activeSession;self.activePolicy=activePolicy
            try checkLease()
            #else
            throw Failure.notOffline
            #endif
        }

        private func checkLease()throws {
            guard activeSession()==session else{throw Failure.wrongLease}
            guard policy.allows,activePolicy()==policy else{throw Failure.version}
        }

        func receive(_ records:[CKRecord],from prior:Data?,to next:Data,moreComing:Bool)throws {
            try checkLease()
            try journal.receiveBootstrap(records,from:prior,to:next,moreComing:moreComing,generation:session.generation,checkLease:checkLease)
        }

        private func ready()throws->Ready {
            try checkLease()
            guard let checkpoint=try journal.bootstrapCheckpoint(),
                  checkpoint.generation==session.generation,checkpoint.cursor==journal.cursor else{throw Failure.invalidChain}
            guard !checkpoint.moreComing else{throw Failure.partial}
            let reducer=try journal.rebuild(includeUnsent:false)
            let claims=try reducer.bootstrapClaims()
            try checkLease()
            var routing=LegacyRoutingPolicy(session:session)
            guard routing.update(claims,final:true,session:session) else{throw Failure.wrongLease}
            return .init(reducer:reducer,policy:routing,cursor:checkpoint.cursor)
        }
        fileprivate func preparedRecoveryCursor()throws->Data {try ready().cursor}
        func replayIntoIsolatedRealm(_ realm:Realm)throws->ReplayReport {
            try ready().reducer.replayIntoIsolatedRealm(realm)
        }
        #if DEBUG
        #if targetEnvironment(simulator)
        struct DialogueReviewTarget:Equatable {
            let novelID:String
            let chapter:Int
            let contentHash:String
            let range:NSRange
            let rowID:String
        }
        struct DialogueReviewActions {
            let isAvailable:(DialogueReviewTarget)->Bool
            let perform:(DialogueReviewTarget,Bool,UUID)throws->Void
        }
        func dialogueReviewActions(realm:Realm)throws->DialogueReviewActions {
            guard realm.configuration.inMemoryIdentifier != nil else{throw Failure.notOffline}
            _ = try ready()
            return .init(isAvailable:{target in
                (try? self.reviewOperation(target,realm:realm)) != nil
            },perform:{target,accept,actionID in
                let (reducer,edit,receiptID,proposalID,slot)=try self.reviewOperation(target,realm:realm,validateOwnership:false)
                try realm.write {
                    try self.checkLease()
                    if accept {
                        try IsolatedOutboundIntent.confirmImportedDialogue(.init(id:actionID,body:.confirm(proposalID:proposalID,edited:edit)),
                            receiptID:receiptID,known:reducer,realm:realm,captured:self.session,active:self.activeSession())
                    } else {
                        try IsolatedOutboundIntent.rejectImportedDialogue(.init(id:actionID,body:.rejectVerifiedDialogue(proposalID:proposalID,receiptID:receiptID,slot:slot)),
                            known:reducer,realm:realm,captured:self.session,active:self.activeSession())
                    }
                    try self.checkLease()
                }
            })
        }

        private func reviewOperation(_ target:DialogueReviewTarget,realm:Realm,validateOwnership:Bool=true)
          throws->(Reducer,Row,UUID,UUID,SlotProof) {
            let reducer=try ready().reducer
            guard let row=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:target.rowID),
                  row.novelID==target.novelID,row.chapterNumber==target.chapter,row.contentHash==target.contentHash,
                  row.location==target.range.location,row.length==target.range.length,
                  let proposalID=UUID(uuidString:row.aiReviewOrigin),let edit=reducer.originalDialogueProposal(proposalID),
                  edit.id.uuidString==target.rowID,let slot=edit.slot,let personID=edit.personID?.uuidString else{throw Failure.incompleteGraph}
            let page=slot.page
            let key=AIAnalysisRealmStore.pendingPhaseID(novelID:page.novelID,chapter:page.chapter,contentHash:page.contentHash,rule:page.ruleIdentity,mode:.dialogue)
            guard let receipt=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:key),
                  let receiptID=UUID(uuidString:receipt.runID) else{throw Failure.incompleteGraph}
            if validateOwnership {
                _ = try IsolatedOutboundIntent.ownedPendingDialogue(edit:edit,proposalID:proposalID,receiptID:receiptID,slot:slot,personID:personID,known:reducer,realm:realm)
                guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
                      person.novelID==page.novelID,person.aiReviewState.isEmpty,!person.isDeleted else{throw Failure.incompleteGraph}
            }
            return (reducer,edit,receiptID,proposalID,slot)
        }

        #endif
        func legacySelector(realm:Realm)throws->IsolatedLegacyCandidateAdapter {
            let verified=try ready()
            return try IsolatedLegacyCandidateAdapter(realm:realm,policy:verified.policy) {
                guard (try? checkLease()) != nil,journal.cursor==verified.cursor,
                      let checkpoint=try? journal.bootstrapCheckpoint()
                else{return false}
                return checkpoint.generation==session.generation && checkpoint.cursor==verified.cursor && !checkpoint.moreComing
            }
        }
        #endif
    }

    #if DEBUG
    /// A foreground tick only. No SceneDelegate hook, push registration,
    /// writer, production session, or fallback to legacy sync.
    @MainActor final class IsolatedForegroundReview {
        enum Failure:Error,Equatable {case staleSession,pageLimit}
        enum Outcome:Equatable {case coalesced,replayed(ReplayReport),recovered(ReplayReport)}
        private struct ExpiredFetch:Error {}
        private var gate:IsolatedBootstrapGate
        private var recovery:IsolatedJournalRecovery?
        private var inFlight=false
        private let transport:Transport
        private let makeRecovery:(IsolatedBootstrapGate)throws->IsolatedJournalRecovery

        init(gate:IsolatedBootstrapGate,transport:Transport,
             makeRecovery:@escaping (IsolatedBootstrapGate)throws->IsolatedJournalRecovery) {
            self.gate=gate;self.transport=transport;self.makeRecovery=makeRecovery
        }

        private func checkCurrent(_ requested:LegacyRoutingPolicy.Session)throws {
            guard requested==gate.session,gate.activeSession()==requested,
                  gate.activePolicy()==gate.policy,gate.policy.allows else{throw Failure.staleSession}
        }

        func foreground(session requested:LegacyRoutingPolicy.Session,into realm:Realm) async throws->Outcome {
            try checkCurrent(requested)
            guard realm.configuration.inMemoryIdentifier != nil,!realm.isInWriteTransaction else{throw ProjectionFailure.notOffline}
            guard !inFlight else{return .coalesced}
            inFlight=true
            defer{inFlight=false}
            if recovery != nil {return try await fetchAndProject(session:requested,into:realm)}
            do {
                return try await fetchAndProject(session:requested,into:realm)
            } catch {
                // Contact/network errors, malformed records and stale sessions
                // are not expiration and must not discard a resumable cursor.
                guard error is ExpiredFetch else{throw error}
                try checkCurrent(requested)
                let staged=try makeRecovery(gate)
                guard staged.gate.session.generation != requested.generation,
                      staged.gate.session.container==requested.container,
                      staged.gate.session.environment==requested.environment,
                      staged.gate.session.accountFingerprint==requested.accountFingerprint,
                      staged.gate.journal.cursor==nil else{throw Failure.staleSession}
                gate=staged.gate;recovery=staged
                return try await fetchAndProject(session:gate.session,into:realm)
            }
        }

        private func fetchAndProject(session:LegacyRoutingPolicy.Session,into realm:Realm) async throws->Outcome {
            for _ in 0..<256 {
                try Task.checkCancellation()
                try checkCurrent(session)
                try await transport.verifyDeployment()
                try checkCurrent(session)
                let before=gate.journal.cursor
                let page:TransportPage
                do{page=try await transport.receive(after:before)}
                catch {
                    if before != nil && (error as? CKError)?.code == .changeTokenExpired {throw ExpiredFetch()}
                    throw error
                }
                try Task.checkCancellation()
                try checkCurrent(session)
                try gate.receive(page.records,from:before,to:page.cursor,moreComing:page.moreComing)
                guard !page.moreComing else{continue}
                if let recovery {
                    try recovery.finish{try Task.checkCancellation();try self.checkCurrent(session)}
                    let report=try recovery.replayActive(into:realm)
                    self.recovery=nil
                    return .recovered(report)
                }
                return .replayed(try gate.replayIntoIsolatedRealm(realm))
            }
            throw Failure.pageLimit
        }
    }

    /// Offline-only recovery. The old file is never deleted, truncated or
    /// reused as a source of readied projection for the new generation.
    struct IsolatedJournalRecovery {
        enum Failure:Error,Equatable {case wrongLease,scope,invalidPointer,missingObserved,conflictingOperation}
        struct Pointer:Codable,Equatable {
            let generation:UUID
            let stageID:UUID
            let cursor:Data // Immutable activation anchor, not the current receive cursor.
        }
        let directory:URL
        let stageID:UUID
        let oldJournal:Journal
        let gate:IsolatedBootstrapGate

        private var activeFile:URL {
            // Only a validated namespace is used (checked in init).
            directory.appendingPathComponent(gate.journal.realm.configuration.fileURL!.lastPathComponent+".active")
        }
        init(directory:URL,stageID:UUID,oldJournal:Journal,gate:IsolatedBootstrapGate)throws {
            guard directory.isFileURL,
                  let old=oldJournal.realm.configuration.fileURL?.standardizedFileURL,
                  let staged=gate.journal.realm.configuration.fileURL?.standardizedFileURL,
                  old != staged,
                  old.lastPathComponent==staged.lastPathComponent,
                  old.pathComponents.starts(with:directory.standardizedFileURL.pathComponents),
                  staged == (try gate.session.journalURL(in:directory.appendingPathComponent(stageID.uuidString,isDirectory:true)).standardizedFileURL)
            else{throw Failure.scope}
            self.directory=directory;self.stageID=stageID;self.oldJournal=oldJournal;self.gate=gate
        }

        private func verifyStage()throws->Data {
            guard !oldJournal.hasZoneLossFence, !gate.journal.hasZoneLossFence else { throw IsolatedZoneLossFence.Failure.held }
            try IsolatedZoneLossFence(directory:directory,session:gate.session).requireOpen()
            guard gate.activeSession()==gate.session,gate.activePolicy()==gate.policy else{throw Failure.wrongLease}
            return try gate.preparedRecoveryCursor()
        }

        /// This is an isolated pointer read, never a fallback to old readiness.
        func activePointer()throws->Pointer? {
            let cursor=try verifyStage()
            guard FileManager.default.fileExists(atPath:activeFile.path) else{return nil}
            let pointer=try JSONDecoder().decode(Pointer.self,from:Data(contentsOf:activeFile))
            guard pointer.generation==gate.session.generation else{return nil}
            guard pointer.stageID==stageID,
                  try gate.journal.selectionMatches(generation:pointer.generation,stageID:stageID,anchor:pointer.cursor,head:cursor)
            else{throw Failure.invalidPointer}
            return pointer
        }

        func replayActive(into realm:Realm)throws->ReplayReport {
            guard try activePointer() != nil else{throw Failure.invalidPointer}
            return try gate.replayIntoIsolatedRealm(realm)
        }

        /// With one coordinator per synthetic scope, staging commit precedes
        /// atomic pointer replacement. Interruption before replacement keeps
        /// the old file untouched; retries reuse the exact immutable IDs.
        @discardableResult func finish(beforeSwitch:()throws->Void={})throws->Pointer {
            let cursor=try verifyStage()
            if let selected=try activePointer(){return selected}
            let prior=try oldJournal.validatedInventory()
            let fresh=try gate.journal.validatedInventory()
            var carry:[Operation]=[]
            for (id,entry) in prior.sorted(by:{$0.key.uuidString<$1.key.uuidString}) {
                if let new=fresh[id] {
                    guard new.operation==entry.operation else{throw Failure.conflictingOperation}
                    if entry.observed && !new.observed {throw Failure.missingObserved}
                } else if entry.observed {
                    throw Failure.missingObserved
                } else {
                    carry.append(entry.operation)
                }
            }
            if !carry.isEmpty {try gate.journal.enqueue(carry)}
            try beforeSwitch()
            guard try verifyStage()==cursor else{throw Failure.invalidPointer}
            let pointer=Pointer(generation:gate.session.generation,stageID:stageID,cursor:cursor)
            try gate.journal.bindSelection(generation:pointer.generation,stageID:stageID,cursor:cursor)
            guard try verifyStage()==cursor else{throw Failure.invalidPointer}
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
            try encoder.encode(pointer).write(to:activeFile,options:[.atomic])
            return pointer
        }
    }
    #endif

    /// One journal file per account/zone. Cursor data is opaque to the
    /// journal (a device transport can later archive CKServerChangeToken).
    /// The caller must keep account-to-file mapping and validate account
    /// identity again after async operations. No cloud implementation here.
    struct Journal {
        enum Failure: Error, Equatable { case staleCursor, invalidStoredEnvelope, unknownAcknowledgement }

        static func configuration(fileURL: URL) -> Realm.Configuration {
            Realm.Configuration(fileURL: fileURL, objectTypes: [AIReviewJournalEntry.self, AIReviewJournalPosition.self])
        }
        private static let positionID = "v1"
        private static let zoneLossID = "zone-loss-v1"
        var hasZoneLossFence: Bool {
            realm.object(ofType: AIReviewJournalPosition.self, forPrimaryKey: Self.zoneLossID) != nil
        }
        func recordZoneLoss() throws {
            guard !hasZoneLossFence else { return }
            try realm.write {
                let fence = AIReviewJournalPosition()
                fence.id = Self.zoneLossID
                realm.add(fence, update: .modified)
            }
        }
        let realm: Realm

        var cursor: Data? {
            realm.object(ofType: AIReviewJournalPosition.self, forPrimaryKey: Self.positionID)?.cursor
        }

        func enqueue(_ operations: [Operation]) throws {
            let records = try AIReviewCloudBoundary.outbound(operations).saves
            try realm.write {
                for record in records { try persist(record, observed: false) }
            }
        }

        func outbound(limit: Int) throws -> (saves: [CKRecord], deletions: [CKRecord.ID]) {
            let rows = realm.objects(AIReviewJournalEntry.self).filter("sentOrReceived = false").sorted(byKeyPath: "id")
            return (try rows.prefix(max(0, limit)).map { try Self.unarchive($0.envelope) }, [])
        }

        /// Pass only IDs explicitly acknowledged by the transport.
        /// Marking sent does not discard the event used to rebuild projection.
        func acknowledge(_ ids: [CKRecord.ID]) throws {
            try realm.write {
                for id in ids {
                    guard id.zoneID == zoneID,
                          let row = realm.object(ofType: AIReviewJournalEntry.self, forPrimaryKey: id.recordName)
                    else { throw Failure.unknownAcknowledgement }
                    row.sentOrReceived = true
                }
            }
        }

        /// A cursor is never advanced ahead of its durable records. Errors,
        /// including one invalid record in the middle, roll back the batch.
        /// Compare opaque input cursor inside the write to reject raced pages.
        func receive(_ records: [CKRecord], from prior: Data?, advancingTo next: Data) throws {
            try realm.write {
                guard cursor == prior else { throw Failure.staleCursor }
                for record in records { try persist(record, observed: true) }
                let position = AIReviewJournalPosition()
                position.id = Self.positionID
                position.cursor = next
                realm.add(position, update: .modified)
            }
        }

        private static let bootstrapID="bootstrap-v2"
        fileprivate func bootstrapCheckpoint()throws->IsolatedBootstrapGate.Checkpoint? {
            guard let data=realm.object(ofType:AIReviewJournalPosition.self,forPrimaryKey:Self.bootstrapID)?.cursor else{return nil}
            return try JSONDecoder().decode(IsolatedBootstrapGate.Checkpoint.self,from:data)
        }
        // Only the verified-page transaction can advance this independent
        // lineage. Journal.receive's mutable cursor alone cannot establish it.
        private struct SelectionChain:Codable {
            let generation:UUID
            let stageID:UUID
            var cursors:[Data]
        }
        private static let selectionID="recovery-selection-v1"
        private func selectionChain()throws->SelectionChain? {
            guard let bytes=realm.object(ofType:AIReviewJournalPosition.self,forPrimaryKey:Self.selectionID)?.cursor else{return nil}
            guard bytes.count<=3*1024*1024 else{throw IsolatedBootstrapGate.Failure.invalidChain}
            let value=try JSONDecoder().decode(SelectionChain.self,from:bytes)
            guard !value.cursors.isEmpty,value.cursors.count<=1024,Set(value.cursors).count==value.cursors.count,
                  value.cursors.allSatisfy({!$0.isEmpty && $0.count<=64*1024}) else{throw IsolatedBootstrapGate.Failure.invalidChain}
            return value
        }
        private func saveSelection(_ chain:SelectionChain)throws {
            let row=AIReviewJournalPosition();row.id=Self.selectionID
            let bytes=try JSONEncoder().encode(chain)
            guard bytes.count<=3*1024*1024 else{throw IsolatedBootstrapGate.Failure.invalidChain}
            row.cursor=bytes;realm.add(row,update:.modified)
        }
        #if DEBUG
        fileprivate func bindSelection(generation:UUID,stageID:UUID,cursor token:Data)throws {
            guard !token.isEmpty,token.count<=64*1024 else{throw IsolatedBootstrapGate.Failure.invalidChain}
            try realm.write {
                guard let verified=try bootstrapCheckpoint(),!verified.moreComing,
                      verified.generation==generation,verified.cursor==token,cursor==token else{throw IsolatedBootstrapGate.Failure.invalidChain}
                if let prior=try selectionChain() {
                    guard prior.generation==generation,prior.stageID==stageID,prior.cursors.last==token else{throw IsolatedBootstrapGate.Failure.invalidChain}
                    // A crash could leave a staged anchor without a selected
                    // pointer. A later finish may use the newer verified tip.
                    try saveSelection(.init(generation:generation,stageID:stageID,cursors:[token]))
                }else{try saveSelection(.init(generation:generation,stageID:stageID,cursors:[token]))}
            }
        }
        fileprivate func selectionMatches(generation:UUID,stageID:UUID,anchor:Data,head:Data)throws->Bool {
            guard let chain=try selectionChain() else{return false}
            return chain.generation==generation && chain.stageID==stageID && chain.cursors.first==anchor && chain.cursors.last==head
        }
        #endif

        fileprivate func receiveBootstrap(_ records:[CKRecord],from prior:Data?,to next:Data,moreComing:Bool,
                                          generation:UUID,checkLease:()throws->Void)throws {
            guard !next.isEmpty,next != prior else{throw IsolatedBootstrapGate.Failure.invalidChain}
            try realm.write {
                try checkLease()
                guard cursor==prior else{throw Failure.staleCursor}
                if let previous=try bootstrapCheckpoint() {
                    guard previous.cursor==prior,previous.generation==generation else{throw IsolatedBootstrapGate.Failure.invalidChain}
                } else if prior != nil {
                    // An older/plain sync cursor is not verified bootstrap.
                    throw IsolatedBootstrapGate.Failure.invalidChain
                }
                if var chain=try selectionChain() {
                    guard chain.generation==generation,chain.cursors.last==prior,chain.cursors.count<1024,
                          next.count<=64*1024,!chain.cursors.contains(next) else{throw IsolatedBootstrapGate.Failure.invalidChain}
                    chain.cursors.append(next)
                    try saveSelection(chain)
                }
                for record in records{try persist(record,observed:true)}
                let marker=AIReviewJournalPosition();marker.id=Self.bootstrapID
                marker.cursor=try JSONEncoder().encode(IsolatedBootstrapGate.Checkpoint(generation:generation,cursor:next,moreComing:moreComing))
                let position=AIReviewJournalPosition();position.id=Self.positionID;position.cursor=next
                realm.add([marker,position],update:.modified)
                try checkLease()
            }
        }

        func replayIntoIsolatedRealm(_ destination:Realm)throws->ReplayReport {
            try rebuild(includeUnsent:false).replayIntoIsolatedRealm(destination)
        }

        func rebuild(includeUnsent:Bool=true) throws -> Reducer {
            var reducer = Reducer()
            let entries=realm.objects(AIReviewJournalEntry.self)
            for row in includeUnsent ? entries:entries.filter("sentOrReceived = true") {
                try reducer.ingest(Self.unarchive(row.envelope))
            }
            return reducer
        }

        #if DEBUG
        fileprivate func validatedInventory()throws->[UUID:(operation:Operation,observed:Bool)] {
            var items:[UUID:(Operation,Bool)]=[:]
            for row in realm.objects(AIReviewJournalEntry.self) {
                let decoded=try AIReviewCloudBoundary.decode(Self.unarchive(row.envelope))
                guard row.id==decoded.id.uuidString else{throw Failure.invalidStoredEnvelope}
                items[decoded.id]=(decoded,row.sentOrReceived)
            }
            return items
        }
        #endif

        private func persist(_ record: CKRecord, observed: Bool) throws {
            let operation = try AIReviewCloudBoundary.decode(record)
            let id = operation.id.uuidString
            if let row = realm.object(ofType: AIReviewJournalEntry.self, forPrimaryKey: id) {
                guard try AIReviewCloudBoundary.decode(Self.unarchive(row.envelope)) == operation else { throw Invalid.reusedID }
                if observed { row.sentOrReceived = true }
                return
            }
            let row = AIReviewJournalEntry()
            row.id = id
            // Persist fresh canonical records, not untrusted CK metadata.
            row.envelope = try NSKeyedArchiver.archivedData(withRootObject: AIReviewCloudBoundary.encode(operation), requiringSecureCoding: true)
            row.sentOrReceived = observed
            realm.add(row)
        }

        private static func unarchive(_ data: Data) throws -> CKRecord {
            guard let record = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKRecord.self, from: data) else {
                throw Failure.invalidStoredEnvelope
            }
            return record
        }
    }
}

extension AIReviewCloudBoundary {
    struct TransportPage {
        let records: [CKRecord]
        let cursor: Data
        let moreComing: Bool
    }

    @MainActor protocol Transport {
        func verifyDeployment() async throws
        func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID>
        func receive(after cursor: Data?) async throws -> TransportPage
    }

    /// A deleted or missing established zone is not an expired cursor.
    /// Partial per-record save failures are classified by the transport.
    private static func isZoneLoss(_ error: Error) -> Bool {
        guard let code = (error as? CKError)?.code else { return false }
        return code == .zoneNotFound || code == .userDeletedZone
    }

    /// Shared by the root writer and every staged file for the same
    /// canonical deployment/account/zone. No reset or reprovisioning API.
    struct IsolatedZoneLossFence {
        enum Failure: Error, Equatable { case scope, held }
        let location: URL
        init(directory: URL, session: LegacyRoutingPolicy.Session) throws {
            let directory = directory.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard directory.isFileURL,
                  FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { throw Failure.scope }
            location = try session.journalURL(in: directory).appendingPathExtension("zone-loss")
        }
        func governs(_ file: URL) -> Bool {
            let file = file.standardizedFileURL
            let scope = location.deletingLastPathComponent().standardizedFileURL
            let parent = file.deletingLastPathComponent()
            return file.lastPathComponent == location.deletingPathExtension().lastPathComponent &&
                (parent == scope || (UUID(uuidString: parent.lastPathComponent) != nil &&
                    parent.deletingLastPathComponent() == scope))
        }
        func requireOpen() throws {
            do {
                _ = try FileManager.default.attributesOfItem(atPath: location.path)
                throw Failure.held // Presence is enough; even a corrupt marker holds.
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
                // Absence is valid only if the canonical directory is still accessible.
                let root = try FileManager.default.attributesOfItem(atPath: location.deletingLastPathComponent().path)
                guard root[.type] as? FileAttributeType == .typeDirectory else { throw Failure.scope }
            }
        }
        func record() throws {
            try Data([1]).write(to: location, options: .atomic)
        }
    }

    #if DEBUG
    struct IsolatedIncarnationPin: Codable, Equatable {
        let container, environment, account: String
        let incarnation: UUID
        fileprivate static let entryID = "physical-incarnation-v1"
        var physicalZone: CKRecordZone.ID {
            .init(zoneName: "ManualDialogueAIReviewV1-" + incarnation.uuidString, ownerName: CKCurrentUserDefaultName)
        }
        func journalURL(in directory: URL) throws -> URL {
            guard directory.isFileURL, [container, environment, account].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 2048 })
            else { throw JournalSync.Failure.incarnationUnavailable }
            let parts = [container, environment, account, physicalZone.zoneName]
            let key = parts.map { String($0.utf8.count) + ":" + $0 }.joined()
            return directory.appendingPathComponent("review-pin-" + AIAnalysisSnapshot.digest(key) + ".realm")
        }
        func requireBound(to journal: Journal, directory: URL) throws {
            let file = try journalURL(in: directory)
            guard journal.realm.configuration.fileURL?.standardizedFileURL == file.standardizedFileURL,
                  let bytes = journal.realm.object(ofType: AIReviewJournalPosition.self, forPrimaryKey: Self.entryID)?.cursor,
                  try JSONDecoder().decode(Self.self, from: bytes) == self
            else { throw JournalSync.Failure.incarnationUnavailable }
        }
        /// Isolated explicit opt-in only. Never binds a populated/unpinned file.
        func bindEmpty(_ journal: Journal, directory: URL) throws {
            let file = try journalURL(in: directory)
            guard journal.realm.configuration.fileURL?.standardizedFileURL == file.standardizedFileURL
            else { throw JournalSync.Failure.incarnationUnavailable }
            try journal.realm.write {
                guard journal.realm.objects(AIReviewJournalEntry.self).isEmpty,
                      journal.realm.objects(AIReviewJournalPosition.self).isEmpty
                else { throw JournalSync.Failure.incarnationUnavailable }
                let row = AIReviewJournalPosition()
                row.id = Self.entryID
                row.cursor = try JSONEncoder().encode(self)
                journal.realm.add(row)
            }
        }
    }

    @MainActor protocol IsolatedIncarnationTransport: Transport {
        /// Account-scoped read only. Never uses the descriptor to select the destination.
        func readCurrentPin() async throws -> IsolatedIncarnationPin?
        func send(_ records: [CKRecord], into zone: CKRecordZone.ID) async throws -> Set<CKRecord.ID>
        func receive(from zone: CKRecordZone.ID, after cursor: Data?) async throws -> TransportPage
    }
    #endif

    #if DEBUG
    /// Candidate only: the caller must supply an explicit opt-in and the
    /// account lease. No startup, UI, CloudKit, or ordinary sync hooks.
    @MainActor final class IsolatedIncarnationActivation {
        enum Failure: Error, Equatable { case unavailable, changed, busy }
        enum Observation: Equatable {
            case absent // A positive authoritative not-found, never timeout.
            case active(pin: IsolatedIncarnationPin, revision: Data, ready: Bool)
        }
        @MainActor protocol Backend: IsolatedIncarnationTransport {
            func observe() async throws -> Observation
            /// Must exclusively create a fresh zone and its matching marker.
            /// Existing zones are errors; there is no reuse/delete API.
            func provisionFresh(_ pin: IsolatedIncarnationPin) async throws
            /// Atomically compare descriptor revision (or absence) and publish.
            func publish(_ pin: IsolatedIncarnationPin, replacing expected: Observation) async throws
        }
        private struct Intent: Codable {
            let version: Int
            let target: IsolatedIncarnationPin // Random incarnation is also the approval nonce.
            let created: Date
        }
        struct Binding {
            let pin: IsolatedIncarnationPin
            let journal: Journal
            let writer: JournalSync
        }
        private let scope: LegacyRoutingPolicy.Session
        private let directory: URL
        private let backend: any Backend
        private let lease: () -> Bool
        private var busy = false

        init(scope: LegacyRoutingPolicy.Session, directory: URL, backend: any Backend, lease: @escaping () -> Bool) {
            self.scope = scope; self.directory = directory; self.backend = backend; self.lease = lease
        }
        private func check() throws {
            try Task.checkCancellation()
            guard lease() else { throw Failure.changed }
        }
        private func matches(_ pin: IsolatedIncarnationPin) -> Bool {
            pin.container == scope.container && pin.environment == scope.environment && pin.account == scope.accountFingerprint
        }
        private func open(_ pin: IsolatedIncarnationPin, existing: Bool) throws -> Journal {
            guard matches(pin) else { throw Failure.changed }
            let url = try pin.journalURL(in: directory)
            guard FileManager.default.fileExists(atPath: url.path) == existing else { throw Failure.unavailable }
            return Journal(realm: try Realm(configuration: Journal.configuration(fileURL: url)))
        }
        private func binding(_ pin: IsolatedIncarnationPin, _ journal: Journal) -> Binding {
            .init(pin: pin, journal: journal, writer: JournalSync(journal: journal, transport: backend,
                pin: pin, directory: directory, sessionIsCurrent: lease))
        }
        /// Passive startup can only resume an existing exact local bind.
        func resume(_ pin: IsolatedIncarnationPin?) async throws -> Binding? {
            try check()
            guard !busy else { throw Failure.busy }
            guard let pin else { return nil }
            busy = true; defer { busy = false }
            let journal = try open(pin, existing: true)
            try pin.requireBound(to: journal, directory: directory)
            guard !journal.hasZoneLossFence else { throw Failure.unavailable }
            guard case .active(let advertised, _, true) = try await backend.observe(),
                  advertised == pin else { throw Failure.unavailable }
            try check()
            return binding(pin, journal)
        }

        private func intentURL() throws -> URL {
            try scope.journalURL(in: directory).appendingPathExtension("activation-intent")
        }

        private func pending() throws -> Intent {
            let url = try intentURL()
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, size.intValue <= 8192 else { throw Failure.unavailable }
            let data = try Data(contentsOf: url)
            guard data.count <= 8192 else { throw Failure.unavailable }
            let intent = try JSONDecoder().decode(Intent.self, from: data)
            let age = Date().timeIntervalSince(intent.created)
            guard intent.version == 1, matches(intent.target), age >= 0, age <= 600 else { throw Failure.unavailable }
            return intent
        }

        /// Positive proof only. Never publishes or provisions on restart.
        /// The caller must explicitly request recovery, not passive startup.
        func recoverApprovedPublication() async throws -> Binding {
            try check()
            guard !busy else { throw Failure.busy }
            busy = true; defer { busy = false }
            let intent = try pending()
            return try await complete(intent)
        }

        private func complete(_ intent: Intent) async throws -> Binding {
            guard case .active(let pin, let revision, true) = try await backend.observe(),
                  pin == intent.target, !revision.isEmpty else { throw Failure.changed }
            try check()
            let latest = try pending()
            guard latest.target == intent.target, latest.created == intent.created else { throw Failure.changed }
            let url = try pin.journalURL(in: directory)
            let journal = try open(pin, existing: FileManager.default.fileExists(atPath: url.path))
            guard !journal.hasZoneLossFence else { throw Failure.unavailable }
            if journal.realm.object(ofType: AIReviewJournalPosition.self, forPrimaryKey: IsolatedIncarnationPin.entryID) != nil {
                try pin.requireBound(to: journal, directory: directory)
            } else {
                // Process may have stopped after opening the file, before the
                // binding transaction; bindEmpty refuses any existing rows.
                try pin.bindEmpty(journal, directory: directory)
            }
            return binding(pin, journal)
        }

        /// First enable requires observed absence. For re-enable, only replace
        /// absence or an exact previously bound descriptor known not ready.
        /// If publication has an ambiguous result, leave any prepared zone
        /// untouched. Recovery can complete only this exact approved intent.
        func enableExplicitly(expected: Observation, replacing old: IsolatedIncarnationPin? = nil) async throws -> Binding {
            try check()
            guard !busy else { throw Failure.busy }
            busy = true; defer { busy = false }
            if let old {
                let oldJournal = try open(old, existing: true)
                try old.requireBound(to: oldJournal, directory: directory)
            }
            switch expected {
            case .absent: break
            case .active(let pin, let revision, let ready):
                guard !ready, !revision.isEmpty, pin == old else { throw Failure.unavailable }
            }
            guard try await backend.observe() == expected else { throw Failure.changed }
            try check()
            let next = IsolatedIncarnationPin(container: scope.container, environment: scope.environment,
                account: scope.accountFingerprint, incarnation: UUID())
            let intent = Intent(version: 1, target: next, created: Date())
            try JSONEncoder().encode(intent).write(to: intentURL(), options: .atomic)
            try await backend.provisionFresh(next)
            try check()
            try await backend.publish(next, replacing: expected)
            try check()
            return try await complete(intent)
        }
    }
    #endif

    #if DEBUG
    /// Disposable custom-zone Lab descriptor seam. The injected calls must
    /// target the verified account's private Development database. No caller
    /// or concrete live database is constructed here.
    @MainActor final class IsolatedLabActivationDescriptor {
        typealias Pin = IsolatedIncarnationPin
        typealias Observation = IsolatedIncarnationActivation.Observation
        enum Failure: Error, Equatable { case scope, malformed, hold }
        private let scope: LegacyRoutingPolicy.Session
        private let descriptorID: CKRecord.ID
        private let verifiedPrivateAccount: () async throws -> String
        private let activeSession: () -> LegacyRoutingPolicy.Session
        private let fetch: (CKRecord.ID) async throws -> CKRecord
        private let save: (CKRecord, CKModifyRecordsOperation.RecordSavePolicy) async throws -> Result<CKRecord, Error>
        private static let container = "iCloud.com.limuraproducts.cloudkitoperationlab"
        private static let kind = "ManualDialogueAIReviewSmokeDeploymentV1"
        private static let operationKind = "ManualDialogueAIReviewSmokeOperationV1"

        init(scope: LegacyRoutingPolicy.Session, run: UUID, entitlements: [String: Any],
             activeSession: @escaping () -> LegacyRoutingPolicy.Session,
             verifiedPrivateAccount: @escaping () async throws -> String,
             fetch: @escaping (CKRecord.ID) async throws -> CKRecord,
             save: @escaping (CKRecord, CKModifyRecordsOperation.RecordSavePolicy) async throws -> Result<CKRecord, Error>) throws {
            guard scope.container == Self.container, scope.environment == "Development",
                  scope.accountFingerprint.utf8.count == 64,
                  scope.accountFingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] == [Self.container]
            else { throw Failure.scope }
            try AIReviewCloudBoundary.requireDevelopmentEntitlements(entitlements, containerID: Self.container)
            self.scope = scope; self.activeSession = activeSession; self.verifiedPrivateAccount = verifiedPrivateAccount
            self.fetch = fetch; self.save = save
            descriptorID = .init(recordName: "review-smoke-descriptor-v1",
                zoneID: .init(zoneName: "ManualDialogueAIReviewSmokeV1-Activation-" + run.uuidString, ownerName: CKCurrentUserDefaultName))
        }

        private func check() async throws {
            try Task.checkCancellation()
            guard activeSession() == scope, try await verifiedPrivateAccount() == scope.accountFingerprint,
                  activeSession() == scope else { throw Failure.scope }
            try Task.checkCancellation()
        }

        private func record(_ id: CKRecord.ID, targetMarker: Bool = false) async throws -> CKRecord? {
            try await check()
            let row: CKRecord
            do { row = try await fetch(id) }
            catch {
                try await check()
                if let e = error as? CKError, e.code == .unknownItem || (targetMarker && e.code == .zoneNotFound) { return nil }
                throw error
            }
            try await check()
            guard row.recordID == id, row.recordType == Self.kind,
                  row["schemaVersion"] as? NSNumber == NSNumber(value: 1),
                  row["operationRecordType"] as? String == Self.operationKind,
                  let tag = row.recordChangeTag, !tag.isEmpty, tag.utf8.count <= 1024
            else { throw Failure.malformed }
            return row
        }

        private func pin(_ id: UUID) -> Pin {
            .init(container: scope.container, environment: scope.environment, account: scope.accountFingerprint, incarnation: id)
        }
        private func ready(_ target: Pin) async throws -> Bool {
            guard target == pin(target.incarnation) else { throw Failure.scope }
            let id = CKRecord.ID(recordName: "review-smoke-ready-v1", zoneID: target.physicalZone)
            guard let marker = try await record(id, targetMarker: true) else { return false }
            guard marker["purpose"] as? String == "ready:" + target.incarnation.uuidString else { throw Failure.malformed }
            return true
        }

        private func snapshot() async throws -> (CKRecord?, Observation) {
            guard let row = try await record(descriptorID) else { return (nil, .absent) }
            guard let value = row["purpose"] as? String, value.hasPrefix("active:"),
                  let id = UUID(uuidString: String(value.dropFirst(7))),
                  value == "active:" + id.uuidString, let tag = row.recordChangeTag
            else { throw Failure.malformed }
            let target = pin(id)
            return (row, .active(pin: target, revision: Data(tag.utf8), ready: try await ready(target)))
        }

        func observe() async throws -> Observation { try await snapshot().1 }

        fileprivate func provision(_ target: Pin,
                                   createExclusively: (CKRecordZone.ID) async throws -> CKRecordZone.ID) async throws {
            guard target == pin(target.incarnation) else { throw Failure.scope }
            try await check()
            // CKModifyRecordZonesOperation does not specify a create-only
            // predicate. The injected provider must supply that guarantee.
            guard try await createExclusively(target.physicalZone) == target.physicalZone else { throw Failure.hold }
            try await check()
            let id = CKRecord.ID(recordName: "review-smoke-ready-v1", zoneID: target.physicalZone)
            guard try await record(id) == nil else { throw Failure.hold }
            let row = CKRecord(recordType: Self.kind, recordID: id)
            row["schemaVersion"] = NSNumber(value: 1)
            row["operationRecordType"] = Self.operationKind
            row["purpose"] = "ready:" + target.incarnation.uuidString
            try await check()
            let saved = try await save(row, .ifServerRecordUnchanged).get()
            try await check()
            guard saved.recordID == id, saved.recordType == Self.kind,
                  saved["purpose"] as? String == "ready:" + target.incarnation.uuidString,
                  let tag = saved.recordChangeTag, !tag.isEmpty,
                  try await ready(target) else { throw Failure.hold }
        }

        /// This is a single-record conditional save, not a transaction with
        /// either target zone. Never retry an ambiguous/rejected save here.
        func publish(_ replacement: Pin, replacing expected: Observation) async throws {
            guard try await ready(replacement) else { throw Failure.hold }
            let (fetched, current) = try await snapshot()
            guard current == expected else { throw Failure.hold }
            let row: CKRecord
            switch expected {
            case .absent:
                guard fetched == nil else { throw Failure.hold }
                row = CKRecord(recordType: Self.kind, recordID: descriptorID)
            case .active(let old, let revision, let isReady):
                guard old != replacement, !isReady, !revision.isEmpty, let fetched,
                      let tag = fetched.recordChangeTag, Data(tag.utf8) == revision else { throw Failure.hold }
                row = fetched // Preserve CloudKit system fields and exact change tag.
            }
            row["schemaVersion"] = NSNumber(value: 1)
            row["operationRecordType"] = Self.operationKind
            row["purpose"] = "active:" + replacement.incarnation.uuidString
            try await check()
            let response: CKRecord
            do { response = try await save(row, .ifServerRecordUnchanged).get() }
            catch let e as CKError where e.code == .unknownItem || e.code == .serverRecordChanged || e.code == .zoneNotFound {
                throw Failure.hold // In particular, never replace using a new CKRecord after stale deletion.
            }
            try await check()
            guard response.recordID == descriptorID, response.recordType == Self.kind,
                  response["purpose"] as? String == "active:" + replacement.incarnation.uuidString,
                  let saved = response.recordChangeTag, !saved.isEmpty,
                  case .active(let active, let revision, true) = try await observe(),
                  active == replacement, revision == Data(saved.utf8)
            else { throw Failure.hold }
        }
    }
    #endif

    #if DEBUG && targetEnvironment(simulator)
    /// Injectable disposable Lab assembly. No CKDatabase constructor or
    /// ordinary entry point; in particular do not implement exclusive create
    /// with a fetch-then-save pair.
    @MainActor final class IsolatedLabActivationBackend: IsolatedIncarnationActivation.Backend {
        typealias Pin = IsolatedIncarnationPin
        typealias Observation = IsolatedIncarnationActivation.Observation
        private let descriptor: IsolatedLabActivationDescriptor
        private let create: (CKRecordZone.ID) async throws -> CKRecordZone.ID
        private let transfer: any IsolatedIncarnationTransport

        init(descriptor: IsolatedLabActivationDescriptor,
             createExclusively: @escaping (CKRecordZone.ID) async throws -> CKRecordZone.ID,
             transfer: any IsolatedIncarnationTransport) {
            self.descriptor = descriptor; self.create = createExclusively; self.transfer = transfer
        }
        func observe() async throws -> Observation { try await descriptor.observe() }
        func provisionFresh(_ pin: Pin) async throws { try await descriptor.provision(pin, createExclusively: create) }
        func publish(_ pin: Pin, replacing expected: Observation) async throws {
            try await descriptor.publish(pin, replacing: expected)
        }
        func readCurrentPin() async throws -> Pin? {
            if case .active(let pin, _, true) = try await observe() { return pin }
            return nil
        }
        func verifyDeployment() async throws { throw IsolatedLabActivationDescriptor.Failure.hold }
        func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> { throw IsolatedLabActivationDescriptor.Failure.hold }
        func receive(after cursor: Data?) async throws -> TransportPage { throw IsolatedLabActivationDescriptor.Failure.hold }

        func send(_ records: [CKRecord], into zone: CKRecordZone.ID) async throws -> Set<CKRecord.ID> {
            guard try await readCurrentPin()?.physicalZone == zone else { throw IsolatedLabActivationDescriptor.Failure.hold }
            return try await transfer.send(records, into: zone)
        }
        func receive(from zone: CKRecordZone.ID, after cursor: Data?) async throws -> TransportPage {
            guard try await readCurrentPin()?.physicalZone == zone else { throw IsolatedLabActivationDescriptor.Failure.hold }
            return try await transfer.receive(from: zone, after: cursor)
        }
    }
    #endif

    @MainActor final class JournalSync {
        enum Failure: Error, Equatable { case busy, invalidAcknowledgement, staleSession, zoneUnavailable, incarnationUnavailable }
        private var active = false
        private var zoneUnavailable = false
        private let journal: Journal
        private let transport: any Transport
        private let sessionIsCurrent:()->Bool
        private let fence: IsolatedZoneLossFence?

        #if DEBUG
        private var binding: (pin: IsolatedIncarnationPin, directory: URL, transport: any IsolatedIncarnationTransport)?
        convenience init(journal: Journal, transport: any IsolatedIncarnationTransport, pin: IsolatedIncarnationPin,
                         directory: URL, sessionIsCurrent: @escaping () -> Bool) {
            self.init(journal: journal, transport: transport, sessionIsCurrent: sessionIsCurrent)
            binding = (pin, directory, transport)
        }
        #endif

        init(journal: Journal, transport: any Transport,fence: IsolatedZoneLossFence? = nil,sessionIsCurrent:@escaping()->Bool={true}) {
            self.journal = journal
            self.transport = transport
            self.sessionIsCurrent=sessionIsCurrent
            self.fence=fence
        }

        private func requireCurrentSession()throws {
            try Task.checkCancellation()
            if journal.realm.configuration.fileURL?.lastPathComponent.hasPrefix("review-pin-") == true {
                #if DEBUG
                guard let binding else { throw Failure.incarnationUnavailable }
                try binding.pin.requireBound(to: journal, directory: binding.directory)
                #else
                throw Failure.incarnationUnavailable
                #endif
            }
            guard sessionIsCurrent() else{throw Failure.staleSession}
            guard !zoneUnavailable, !journal.hasZoneLossFence else { throw Failure.zoneUnavailable }
            if let file = journal.realm.configuration.fileURL,
               file.lastPathComponent.hasPrefix("review-v2-") || fence != nil {
                guard let fence, fence.governs(file) else { throw Failure.zoneUnavailable }
            }
            do { try fence?.requireOpen() } catch { throw Failure.zoneUnavailable }
        }

        /// Bounded call. The caller can schedule another pull if more pages remain.
        @discardableResult func synchronizeOnePage() async throws -> Bool {
            guard !zoneUnavailable, !journal.hasZoneLossFence else { throw Failure.zoneUnavailable }
            guard !active else { throw Failure.busy }
            active = true
            defer { active = false }
            do {
                return try await synchronizeCurrentPage()
            } catch {
                guard AIReviewCloudBoundary.isZoneLoss(error) else { throw error }
                try requireCurrentSession()
                // Hold this writer rather than treating a lost zone as a
                // fresh deployment or retrying the queued mutations.
                zoneUnavailable = true
                // Attempt both journal-local and namespace-wide persistence;
                // failure in either store must not skip attempting the other.
                let durableScope = Result { try fence?.record() }
                try journal.recordZoneLoss()
                try durableScope.get()
                throw Failure.zoneUnavailable
            }
        }

        private func synchronizeCurrentPage() async throws -> Bool {
            try requireCurrentSession()
            try await verifyTarget()
            try requireCurrentSession()
            let outbound = try journal.outbound(limit: 50).saves
            if !outbound.isEmpty {
                let acknowledged = try await sendToTarget(outbound)
                guard acknowledged.isSubset(of: Set(outbound.map(\.recordID))) else { throw Failure.invalidAcknowledgement }
                try requireCurrentSession()
                try await verifyTarget()
                try requireCurrentSession()
                try journal.acknowledge(Array(acknowledged))
            }
            let cursor = journal.cursor
            let page = try await receiveFromTarget(after: cursor)
            try requireCurrentSession()
            try await verifyTarget()
            try requireCurrentSession()
            try journal.receive(page.records, from: cursor, advancingTo: page.cursor)
            return page.moreComing
        }

        private func verifyTarget() async throws {
            #if DEBUG
            if let binding {
                try binding.pin.requireBound(to: journal, directory: binding.directory)
                guard try await binding.transport.readCurrentPin() == binding.pin else { throw Failure.incarnationUnavailable }
                return
            }
            #endif
            try await transport.verifyDeployment()
        }

        private func sendToTarget(_ outbound: [CKRecord]) async throws -> Set<CKRecord.ID> {
            #if DEBUG
            if let binding { return try await binding.transport.send(outbound, into: binding.pin.physicalZone) }
            #endif
            return try await transport.send(outbound)
        }

        private func receiveFromTarget(after cursor: Data?) async throws -> TransportPage {
            #if DEBUG
            if let binding { return try await binding.transport.receive(from: binding.pin.physicalZone, after: cursor) }
            #endif
            return try await transport.receive(after: cursor)
        }

    }
}

extension AIReviewCloudBoundary {
    enum DevelopmentProofFailure: Error { case provisioning }
    static func requireDevelopmentEntitlements(_ signedEntitlements: [String: Any], containerID: String) throws {
        guard containerID != "iCloud.com.limuraproducts.novelspeaker",
              signedEntitlements["com.apple.developer.icloud-container-environment"] as? String == "Development",
              (signedEntitlements["com.apple.developer.icloud-container-identifiers"] as? [String])?.contains(containerID) == true,
              (signedEntitlements["com.apple.developer.icloud-services"] as? [String])?.contains("CloudKit") == true
        else { throw DevelopmentProofFailure.provisioning }
    }

}

#if DEBUG && targetEnvironment(simulator)
import CryptoKit

extension AIReviewCloudBoundary {
    /// Not instantiated by the app. This is opt-in developer test support only.
    /// Before constructing, an external harness must inspect the signed app
    /// entitlements via codesign (not the source plist) and supply them.
    @MainActor final class DevelopmentSmokeTransport: Transport {
        enum Failure: Error, Equatable { case provisioning, account, deployment, record, deletion }
        private let container: CKContainer
        private let expectedAccountHash: String
        private let smokeNovelID: String
        private let remoteZone: CKRecordZone.ID
        static let deploymentType = "ManualDialogueAIReviewSmokeDeploymentV1"
        static let operationType = "ManualDialogueAIReviewSmokeOperationV1"
        static let deploymentRecordName = "review-smoke-deployment"
        private var database: CKDatabase { container.privateCloudDatabase }

        init(container: CKContainer, externallyVerifiedSignedEntitlements: [String: Any],
             expectedAccountHash: String, isolatedRunID: UUID) throws {
            guard let containerID = container.containerIdentifier else { throw Failure.provisioning }
            try AIReviewCloudBoundary.requireDevelopmentEntitlements(externallyVerifiedSignedEntitlements, containerID: containerID)
            guard expectedAccountHash.count == 64,
                  expectedAccountHash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw Failure.account }
            self.container = container
            self.expectedAccountHash = expectedAccountHash
            smokeNovelID = "synthetic-review-smoke-" + isolatedRunID.uuidString
            remoteZone = CKRecordZone.ID(zoneName: "ManualDialogueAIReviewSmokeV1-" + isolatedRunID.uuidString, ownerName: CKCurrentUserDefaultName)
        }

        private func verifyAccount() async throws {
            guard try await container.accountStatus() == .available else { throw Failure.account }
            let id = try await container.userRecordID()
            let hash = SHA256.hash(data: Data(id.recordName.utf8)).map { String(format: "%02x", $0) }.joined()
            guard hash == expectedAccountHash else { throw Failure.account }
        }

        func verifyDeployment() async throws {
            try await verifyAccount()
            // Read only: never create a zone, initialize a schema, or delete CloudKit records.
            let deployment = try await database.record(for: .init(recordName: Self.deploymentRecordName, zoneID: remoteZone))
            try await verifyAccount()
            guard deployment.recordType == Self.deploymentType,
                  deployment["schemaVersion"] as? NSNumber == NSNumber(value: 1),
                  deployment["purpose"] as? String == "synthetic-development-only",
                  deployment["operationRecordType"] as? String == Self.operationType
            else { throw Failure.deployment }
        }

        private static func validateSynthetic(_ op: Operation, novelID smokeNovelID: String) throws {
            switch op.body {
            case .proposal(let row), .confirm(_, let row):
                guard row.novelID == smokeNovelID else { throw Failure.record }
            case .verifiedPhaseReceipt(let page,_,_):
                guard page.novelID == smokeNovelID else { throw Failure.record }
            case .humanClear(let slot):
                guard slot.page.novelID == smokeNovelID else { throw Failure.record }
            case .phaseReceipt(let novelID, _, _):
                guard novelID == smokeNovelID else { throw Failure.record }
            case .rejectVerifiedDialogue(_,_,let slot):
                guard slot.page.novelID == smokeNovelID else { throw Failure.record }
            case .reject:
                break // The remote zone is unique to this synthetic run.
            }
        }

        private static func localRecord(from remote: CKRecord, zone remoteZone: CKRecordZone.ID, novelID: String) throws -> CKRecord {
            guard remote.recordID.zoneID == remoteZone, remote.recordType == Self.operationType else { throw Failure.record }
            let local = CKRecord(recordType: recordType, recordID: .init(recordName: remote.recordID.recordName, zoneID: zoneID))
            for key in ["schemaVersion", "payload"] { local[key] = remote[key] }
            try Self.validateSynthetic(decode(local),novelID:novelID)
            return local
        }

        /// Shared by save success and serverRecordChanged. A record in the
        /// expected zone/type is only an ACK if its decoded operation matches.
        static func acknowledgement(for local:CKRecord,result:Result<CKRecord,Error>,
                                    zone:CKRecordZone.ID,novelID:String)throws->CKRecord.ID? {
            let saved:CKRecord
            switch result {
            case .success(let record): saved=record
            case .failure(let error):
                guard let conflict=error as? CKError,conflict.code == .serverRecordChanged,
                      let existing=conflict.serverRecord else{return nil}
                saved=existing
            }
            let sent=try decode(local)
            try validateSynthetic(sent,novelID:novelID)
            guard try decode(localRecord(from:saved,zone:zone,novelID:novelID))==sent else{throw Invalid.reusedID}
            return local.recordID
        }

        func send(_ records: [CKRecord]) async throws -> Set<CKRecord.ID> {
            try await verifyDeployment()
            let remote = try records.map { local in
                try Self.validateSynthetic(decode(local),novelID:smokeNovelID)
                let record = CKRecord(recordType: Self.operationType, recordID: .init(recordName: local.recordID.recordName, zoneID: remoteZone))
                for key in ["schemaVersion", "payload"] { record[key] = local[key] }
                return record
            }
            let response = try await database.modifyRecords(saving: remote, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false)
            try await verifyAccount()
            var acknowledged = Set<CKRecord.ID>()
            for (local, destination) in zip(records, remote) {
                guard let result = response.saveResults[destination.recordID] else { continue }
                if case .failure(let error) = result, AIReviewCloudBoundary.isZoneLoss(error) { throw error }
                if let id=try Self.acknowledgement(for:local,result:result,zone:remoteZone,novelID:smokeNovelID) {
                    acknowledged.insert(id)
                }
            }
            return acknowledged
        }

        func receive(after cursor: Data?) async throws -> TransportPage {
            try await verifyDeployment()
            let token: CKServerChangeToken?
            if let cursor {
                guard let saved = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: cursor) else { throw Failure.record }
                token = saved
            } else { token = nil }
            let changes = try await database.recordZoneChanges(inZoneWith: remoteZone, since: token, desiredKeys: ["schemaVersion", "payload"], resultsLimit: 100)
            try await verifyAccount()
            guard changes.deletions.isEmpty else { throw Failure.deletion }
            let records = try changes.modificationResultsByID.values.compactMap { value -> CKRecord? in
                let remote = try value.get().record
                if remote.recordID.recordName == Self.deploymentRecordName && remote.recordType == Self.deploymentType { return nil }
                return try Self.localRecord(from:remote,zone:remoteZone,novelID:smokeNovelID)
            }
            let next = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
            return .init(records: records, cursor: next, moreComing: changes.moreComing)
        }
    }
}
#endif

#if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
@objc final class AIReviewCurrentAssignmentRecord: Object {
    @objc dynamic var id = ""
    @objc dynamic var payload = Data()
    override class func primaryKey() -> String? { "id" }
    override class func shouldIncludeInDefaultSchema() -> Bool {
        #if IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        return DeveloperAuthoredProfile.selectedBundle
        #else
        return false
        #endif
    }
}

extension AIReviewCloudBoundary {
    /// Offline current-state experiment; no registration with IceCream/CloudKit.
    enum CurrentAssignment {
        enum Failure: Error, Equatable { case invalid, wrongBody, collision, stale, exhausted, notIsolated }

        struct Slot: Codable, Equatable {
            let page: PageProof
            let location, length: Int
            var valid: Bool {
                SlotProof(page: page, location: location, length: length).valid &&
                DialogueDetectionRule(rawValue: page.ruleIdentity) != nil
            }
            var key: String {
                // V1: exact UTF-8 values, byte-length prefix, fixed order and
                // decimal integers. Do not reuse V1 for a changed detector.
                let values = [page.novelID, String(page.chapter), page.contentHash,
                              page.ruleIdentity, String(location), String(length)]
                return "assignment-v1-" + AIAnalysisSnapshot.digest(values.map { String($0.utf8.count) + ":" + $0 }.joined())
            }
            func matches(body: String, rule: DialogueDetectionRule) -> Bool {
                valid && page.ruleIdentity == rule.rawValue && page.contentHash == ManualDialogueDetector.hash(body) &&
                ManualDialogueDetector.candidates(body, rule: rule).contains { $0.range == NSRange(location: location, length: length) }
            }
        }

        struct Stamp: Codable, Equatable, Comparable {
            let revision: UInt64
            let writer: UUID // Stable replica namespace, not an account or clock.
            var valid: Bool { revision > 0 && revision <= UInt64(Int64.max) }
            static func < (a: Self, b: Self) -> Bool {
                if a.revision != b.revision { return a.revision < b.revision }
                return a.writer.uuidString < b.writer.uuidString
            }
        }

        enum Speaker: Codable, Equatable {
            case person(String), voice(String), narration
            var digest: String {
                let tag: String, payload: String
                switch self {
                case .person(let id): tag = "person"; payload = id
                case .voice(let id): tag = "voice"; payload = id
                case .narration: tag = "narration"; payload = ""
                }
                return AIAnalysisSnapshot.digest("assignment-speaker-v1|" + tag + "|" + String(payload.utf8.count) + ":" + payload)
            }
            var valid: Bool {
                switch self {
                case .person(let id), .voice(let id): return !id.isEmpty && id.utf8.count <= 256
                case .narration: return true
                }
            }
        }

        enum Value: Codable, Equatable {
            case candidate(id: UUID, speaker: Speaker, rejected: Bool)
            case human(Speaker)
            case humanClear
            case rejection(id: UUID, speakerDigest: String)

            var isHuman: Bool {
                switch self { case .candidate, .rejection: return false; case .human, .humanClear: return true }
            }
            var valid: Bool {
                switch self {
                case .candidate(_, let speaker, _), .human(let speaker): return speaker.valid
                case .humanClear: return true
                case .rejection(_, let hash): return CurrentAssignment.validDigest(hash)
                }
            }
        }

        struct State: Codable, Equatable {
            let version: Int
            let slot: Slot
            let stamp: Stamp
            let value: Value
            let generation: UUID?

            init(slot: Slot, stamp: Stamp, value: Value, generation: UUID? = nil) {
                self.version = 1; self.slot = slot; self.stamp = stamp; self.value = value; self.generation = generation
            }

            var valid: Bool { version == 1 && slot.valid && stamp.valid && value.valid }

            /// A rejection is a bit on the *same* proposal revision, above
            /// that proposal only; it cannot beat a replacement revision.
            static func join(_ a: Self?, _ b: Self) throws -> Self {
                guard b.valid else { throw Failure.invalid }
                guard let a else { return b }
                guard a.valid, a.slot == b.slot, a.slot.key == b.slot.key, a.generation == b.generation else { throw Failure.collision }
                if a == b { return a }
                if a.value.isHuman != b.value.isHuman { return a.value.isHuman ? a : b }
                if a.stamp != b.stamp { return a.stamp > b.stamp ? a : b }
                if case .candidate(let ai, let aspeaker, let ar) = a.value,
                   case .candidate(let bi, let bspeaker, let br) = b.value,
                   ai == bi, aspeaker == bspeaker, ar != br { return ar ? a : b }
                if case .rejection(let id, let hash) = a.value,
                   case .candidate(let bid, let speaker, _) = b.value, id == bid, hash == speaker.digest { return a }
                if case .rejection(let id, let hash) = b.value,
                   case .candidate(let aid, let speaker, _) = a.value, id == aid, hash == speaker.digest { return b }
                throw Failure.collision // Same writer/revision with different payload.
            }
        }

        enum Edit {
            case propose(UUID, Speaker)
            case confirm(UUID, Stamp, Speaker)
            case reject(UUID, Stamp)
            case set(Speaker)
            case clear

            func state(slot: Slot, existing: State?, writer: UUID, generation: UUID?) throws -> State {
                if case .reject(let candidate, let stamp) = self {
                    guard let existing, existing.stamp == stamp,
                          case .candidate(let id, let speaker, false) = existing.value, id == candidate
                    else { throw Failure.stale }
                    return State(slot: slot, stamp: stamp, value: .rejection(id: id, speakerDigest: speaker.digest), generation: generation)
                }
                let current = existing?.stamp.revision ?? 0
                guard current < UInt64(Int64.max) else { throw Failure.exhausted }
                let next = Stamp(revision: current + 1, writer: writer)
                let value: Value
                switch self {
                case .propose(let id, let speaker):
                    guard existing?.value.isHuman != true else { throw Failure.stale }
                    value = .candidate(id: id, speaker: speaker, rejected: false)
                case .confirm(let candidate, let stamp, let speaker):
                    guard let existing, existing.stamp == stamp,
                          case .candidate(let id, _, false) = existing.value, id == candidate
                    else { throw Failure.stale }
                    value = .human(speaker)
                case .set(let speaker): value = .human(speaker)
                case .clear: value = .humanClear
                case .reject: throw Failure.invalid
                }
                let result = State(slot: slot, stamp: next, value: value, generation: generation)
                guard result.valid else { throw Failure.invalid }
                return result
            }
        }

        private static func validDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }

        // Projected mode stores only this linkage or tombstone. No populated
        // speaker/person/voice value is serialized into the metadata.
        struct RowAuthority: Codable {
            enum Marker: Codable {
                case populated(rowID: String, speakerDigest: String, proposal: UUID?)
                case clear
                case rejection(id: UUID, speakerDigest: String)
            }
            let format: Int
            let slot: Slot
            let stamp: Stamp
            let generation: UUID
            let marker: Marker
            var valid: Bool {
                guard format == 2, slot.valid, stamp.valid else { return false }
                switch marker {
                case .populated(let rowID, let hash, _): return UUID(uuidString: rowID) != nil && CurrentAssignment.validDigest(hash)
                case .clear: return true
                case .rejection(_, let hash): return CurrentAssignment.validDigest(hash)
                }
            }
        }

        // The detached state model remains useful to exercise merges and wire
        // snapshots. Projected mode deliberately will not migrate its rows.
        enum StoredAssignment {
            case detached(State)
            case linked(RowAuthority)
            init(_ row: AIReviewCurrentAssignmentRecord) throws {
                guard row.payload.count <= 8192 else { throw Failure.invalid }
                if let meta = try? JSONDecoder().decode(RowAuthority.self, from: row.payload) {
                    guard meta.valid, meta.slot.key == row.id else { throw Failure.collision }
                    self = .linked(meta)
                } else {
                    let state = try JSONDecoder().decode(State.self, from: row.payload)
                    guard state.valid, state.slot.key == row.id else { throw Failure.collision }
                    self = .detached(state)
                }
            }
            var slot: Slot {
                switch self { case .detached(let s): return s.slot; case .linked(let m): return m.slot }
            }
            var generation: UUID? {
                switch self { case .detached(let s): return s.generation; case .linked(let m): return m.generation }
            }
        }

        struct Store {
            private let realm: Realm
            private let source: Realm
            private let projectsEffectiveRows: Bool
            init(realm: Realm, source: Realm, projectsEffectiveRows: Bool = false) throws {
                guard IsolatedCurrentStateFixture.permits(realm), IsolatedCurrentStateFixture.permits(source),
                      realm.schema.objectSchema.contains(where: { $0.className == AIReviewCurrentAssignmentRecord.className() }),
                      (realm == source || (realm.schema.objectSchema.map(\.className) == [AIReviewCurrentAssignmentRecord.className()] &&
                        !source.schema.objectSchema.contains(where: { $0.className == AIReviewBodyAuthorityRecord.className() })))
                else { throw Failure.notIsolated }
                guard !projectsEffectiveRows || (realm == source &&
                    realm.schema.objectSchema.contains(where: { $0.className == AIReviewBodyAuthorityRecord.className() }))
                else { throw Failure.notIsolated }
                self.realm = realm; self.source = source; self.projectsEffectiveRows = projectsEffectiveRows
            }

            private func validate(_ slot: Slot) throws {
                guard slot.valid,
                      let stored = DialogueRuleStore.persistedStory(realm: source, novelID: slot.page.novelID, chapter: slot.page.chapter),
                      let rule = DialogueRuleStore.configured(realm: source, novelID: slot.page.novelID),
                      slot.matches(body: stored.content, rule: rule)
                else { throw Failure.wrongBody }
            }

            func get(_ slot: Slot, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head? = nil) throws -> State? {
                try realm.write {
                    try AIAnalysisRealmStore.IsolatedBodyRetirement.fence(realm: realm, page: slot.page, offered: head)
                    try validate(slot)
                    return try read(slot, generation: head?.token)
                }
            }

            func getInsideWrite(_ slot: Slot, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head) throws -> State? {
                guard realm.isInWriteTransaction else { throw Failure.invalid }
                try AIAnalysisRealmStore.IsolatedBodyRetirement.fence(realm: realm, page: slot.page, offered: head)
                try validate(slot)
                return try read(slot, generation: head.token)
            }

            func rowIDInsideWrite(_ slot: Slot, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head) throws -> String {
                guard try getInsideWrite(slot, head: head) != nil,
                      let row = realm.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slot.key),
                      case .linked(let meta) = try StoredAssignment(row), case .populated(let id, _, _) = meta.marker
                else { throw Failure.collision }
                return id
            }

            private func read(_ slot: Slot, generation: UUID?) throws -> State? {
                guard let row = realm.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slot.key) else {
                    if projectsEffectiveRows, matching(slot).contains(where: { $0.aiReviewOrigin.hasPrefix("current-state:") }) {
                        throw Failure.collision
                    }
                    return nil
                }
                let stored = try StoredAssignment(row)
                guard stored.slot == slot else { throw Failure.collision }
                switch (projectsEffectiveRows, stored) {
                case (false, .detached(let state)): return state.generation == generation ? state : nil
                case (true, .linked(let meta)):
                    return meta.generation == generation ? try resolved(meta) : nil
                default: throw Failure.collision
                }
            }

            private func matching(_ slot: Slot) -> Results<RealmManualDialogueAssignment> {
                let p = slot.page
                return realm.objects(RealmManualDialogueAssignment.self).filter(
                    "novelID = %@ AND chapterNumber = %@ AND contentHash = %@ AND location = %@ AND length = %@ AND isDeleted = false",
                    p.novelID, p.chapter, p.contentHash, slot.location, slot.length)
            }

            private func resolved(_ meta: RowAuthority) throws -> State {
                let rows = matching(meta.slot)
                let value: Value
                switch meta.marker {
                case .clear:
                    guard rows.isEmpty else { throw Failure.collision }
                    value = .humanClear
                case .rejection(let id, let hash):
                    guard rows.isEmpty else { throw Failure.collision }
                    value = .rejection(id: id, speakerDigest: hash)
                case .populated(let rowID, let hash, let proposal):
                    guard rows.count == 1, let row = rows.first, row.id == rowID,
                          row.aiReviewOrigin == "current-state:" + meta.generation.uuidString,
                          row.aiReviewState == (proposal == nil ? "" : AIAnalysisRealmStore.pendingState)
                    else { throw Failure.collision }
                    let speaker: Speaker
                    switch row.kind {
                    case "person" where row.speakerID.isEmpty: speaker = .person(row.personID)
                    case "speaker" where row.personID.isEmpty: speaker = .voice(row.speakerID)
                    case "normal" where row.personID.isEmpty && row.speakerID.isEmpty: speaker = .narration
                    default: throw Failure.collision
                    }
                    try validateSpeaker(speaker, page: meta.slot.page)
                    guard speaker.digest == hash else { throw Failure.collision }
                    value = proposal.map { .candidate(id: $0, speaker: speaker, rejected: false) } ?? .human(speaker)
                }
                return State(slot: meta.slot, stamp: meta.stamp, value: value, generation: meta.generation)
            }

            private func put(_ candidate: State) throws {
                let row = AIReviewCurrentAssignmentRecord(); row.id = candidate.slot.key
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                if projectsEffectiveRows {
                    guard let generation = candidate.generation else { throw Failure.stale }
                    let marker: RowAuthority.Marker
                    switch candidate.value {
                    case .humanClear: marker = .clear
                    case .rejection(let id, let hash): marker = .rejection(id: id, speakerDigest: hash)
                    case .candidate(let id, let speaker, true): marker = .rejection(id: id, speakerDigest: speaker.digest)
                    case .human(let speaker), .candidate(_, let speaker, false):
                        guard let id = matching(candidate.slot).first?.id else { throw Failure.collision }
                        let proposal: UUID?
                        if case .candidate(let pid, _, false) = candidate.value { proposal = pid } else { proposal = nil }
                        marker = .populated(rowID: id, speakerDigest: speaker.digest, proposal: proposal)
                    }
                    let meta = RowAuthority(format: 2, slot: candidate.slot, stamp: candidate.stamp, generation: generation, marker: marker)
                    _ = try resolved(meta)
                    row.payload = try encoder.encode(meta)
                } else {
                    row.payload = try encoder.encode(candidate)
                }
                guard row.payload.count <= 8192 else { throw Failure.invalid }
                realm.add(row, update: .modified)
            }

            /// Calls the same effective-row resolver as normal playback, but
            /// hides only managed projections from another body generation.
            func loadEffective(novelID: String, cache: StoryTextClassifier.SpeakerSettingCache, page: Int? = nil) throws -> ManualDialogueSettings {
                guard projectsEffectiveRows else { throw Failure.notIsolated }
                return ManualDialogueSettings.load(realm: realm, novelID: novelID, cache: cache, page: page, includeAssignment: includesEffectiveRow)
            }

            func supportsPreview(_ domain: Realm) -> Bool { projectsEffectiveRows && realm == domain }

            func includesEffectiveRow(_ row: RealmManualDialogueAssignment) -> Bool {
                guard projectsEffectiveRows else { return false }
                guard row.aiReviewOrigin.hasPrefix("current-state:") else { return true }
                guard row.aiReviewOrigin == AIAnalysisRealmStore.IsolatedBodyRetirement.projectionOwner(
                    realm: realm, novelID: row.novelID, chapter: row.chapterNumber, hash: row.contentHash),
                      let rule = DialogueRuleStore.configured(realm: realm, novelID: row.novelID)
                else { return false }
                let page = PageProof(novelID: row.novelID, chapter: row.chapterNumber, contentHash: row.contentHash, ruleIdentity: rule.rawValue)
                let slot = Slot(page: page, location: row.location, length: row.length)
                guard (try? validate(slot)) != nil,
                      let stored = realm.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: slot.key),
                      case .linked(let meta)? = try? StoredAssignment(stored),
                      case .populated(let id, _, _) = meta.marker, id == row.id
                else { return false }
                return (try? resolved(meta)) != nil
            }

            private func validateSpeaker(_ speaker: Speaker, page: PageProof) throws {
                guard speaker.valid else { throw Failure.invalid }
                switch speaker {
                case .person(let id):
                    guard let effective=ManualDialogueStore.effectivePersonID(realm:realm,novel:page.novelID,id:id),
                          let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: effective),
                          person.novelID == page.novelID, !person.isDeleted, person.aiReviewState != AIAnalysisRealmStore.rejectedState
                    else { throw Failure.invalid }
                case .voice(let id):
                    guard RealmSpeakerSetting.SearchFromWith(realm: realm, name: id) != nil else { throw Failure.invalid }
                case .narration: break
                }
            }

            private func project(_ value: State) throws {
                guard projectsEffectiveRows else { return }
                let p = value.slot.page
                let range = NSRange(location: value.slot.location, length: value.slot.length)
                guard let generation = value.generation else { throw Failure.stale }
                let owner = "current-state:" + generation.uuidString
                let matching = matching(value.slot)
                let staleOwner: String?
                if let old = realm.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: value.slot.key),
                   case .linked(let previous) = try StoredAssignment(old),
                   previous.slot == value.slot, previous.generation != generation {
                    staleOwner = "current-state:" + previous.generation.uuidString
                } else { staleOwner = nil }
                // Replacing the previous generation of this exact owned
                // projection is fine. An arbitrary ordinary/manual row is not.
                guard matching.allSatisfy({ $0.aiReviewOrigin == owner || $0.aiReviewOrigin == staleOwner })
                else { throw Failure.collision }
                let speaker: Speaker, pending: Bool
                switch value.value {
                case .humanClear, .candidate(_, _, true), .rejection:
                    try ManualDialogueStore.clearDialogueRanges(realm: realm, novelID: p.novelID, chapter: p.chapter,
                        hash: p.contentHash, ranges: [range], isolatedProjection: true)
                    return
                case .human(let picked): speaker = picked; pending = false
                case .candidate(_, let picked, false): speaker = picked; pending = true
                }
                try validateSpeaker(speaker, page: p)
                let kind: String, personID: String, speakerID: String
                switch speaker {
                case .person(let id): kind = "person"; personID = id; speakerID = ""
                case .voice(let id): kind = "speaker"; personID = ""; speakerID = id
                case .narration: kind = "normal"; personID = ""; speakerID = ""
                }
                try ManualDialogueStore.setDialogueRanges(realm: realm, novelID: p.novelID, chapter: p.chapter,
                    hash: p.contentHash, ranges: [range], kind: kind, personID: personID, speakerID: speakerID,
                    isolatedProjection: true, pending: pending, projectionOwner: owner)
            }

            @discardableResult func merge(_ offered: State, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head? = nil) throws -> State {
                try realm.write { try mergeInsideWrite(offered, head: head) }
            }

            @discardableResult func mergeInsideWrite(_ offered: State, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head?) throws -> State {
                guard realm.isInWriteTransaction else { throw Failure.invalid }
                try AIAnalysisRealmStore.IsolatedBodyRetirement.fence(realm: realm, page: offered.slot.page, offered: head)
                try validate(offered.slot)
                guard offered.generation == head?.token else { throw Failure.stale }
                guard offered.valid else { throw Failure.invalid }
                let current = try read(offered.slot, generation: head?.token)
                let incoming: State
                if projectsEffectiveRows, case .candidate(let id, let speaker, true) = offered.value {
                    incoming = .init(slot: offered.slot, stamp: offered.stamp, value: .rejection(id: id, speakerDigest: speaker.digest), generation: offered.generation)
                } else { incoming = offered }
                let joined = try State.join(current, incoming)
                if joined != current { try project(joined); try put(joined) }
                return joined
            }

            @discardableResult func edit(_ slot: Slot, _ edit: Edit, writer: UUID, head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head? = nil) throws -> State {
                try realm.write { try editInsideWrite(slot, edit, writer: writer, head: head) }
            }

            @discardableResult func editInsideWrite(_ slot: Slot, _ edit: Edit, writer: UUID,
                                                    head: AIAnalysisRealmStore.IsolatedBodyRetirement.Head?) throws -> State {
                guard realm.isInWriteTransaction else { throw Failure.invalid }
                try AIAnalysisRealmStore.IsolatedBodyRetirement.fence(realm: realm, page: slot.page, offered: head)
                try validate(slot)
                let current = try read(slot, generation: head?.token)
                let proposed = try edit.state(slot: slot, existing: current, writer: writer, generation: head?.token)
                let joined = try State.join(current, proposed)
                try project(joined)
                try put(joined)
                return joined
            }
        }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
extension AIReviewCloudBoundary {
    /// A disposable assignment wire seam; the caller must supply a private
    /// Lab database and atomic-capable physical zone. No live caller ships.
    @MainActor final class IsolatedCurrentAssignmentWire {
        typealias State = CurrentAssignment.State
        typealias Head = AIAnalysisRealmStore.IsolatedBodyRetirement.Head
        typealias Save = ([CKRecord], CKModifyRecordsOperation.RecordSavePolicy, Bool) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
        enum Failure: Error, Equatable { case scope, stale, invalid, ambiguous, conflict }
        struct BodyDescriptor: Codable, Equatable {
            let id: UUID
            let byteCount: Int
            let digest: String
            static let maxBytes = 1024 * 1024
            var valid: Bool {
                byteCount >= 0 && byteCount <= Self.maxBytes && digest.utf8.count == 64 &&
                    digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            func verified(_ data: Data, as head: Head) throws -> String {
                guard valid, data.count == byteCount, let text = String(data: data, encoding: .utf8),
                      Data(text.utf8) == data, AIAnalysisSnapshot.digest(text) == digest,
                      ManualDialogueDetector.hash(text) == head.page.contentHash else { throw Failure.invalid }
                return text
            }
        }
        struct HeadValue: Codable, Equatable {
            let head: Head
            let writeNonce: UUID
            let body: BodyDescriptor?
            let predecessor: Head?
            init(head: Head, writeNonce: UUID, body: BodyDescriptor? = nil, predecessor: Head? = nil) {
                self.head = head; self.writeNonce = writeNonce; self.body = body; self.predecessor = predecessor
            }
        }
        struct VerifiedBody {
            let head: Head
            let descriptor: BodyDescriptor
            let text: String
            let predecessor: Head?
            fileprivate let changeTag: String
            fileprivate let pin: IsolatedIncarnationPin
            fileprivate init(head: Head, descriptor: BodyDescriptor, text: String, predecessor: Head?,
                             changeTag: String, pin: IsolatedIncarnationPin) {
                self.head = head; self.descriptor = descriptor; self.text = text; self.predecessor = predecessor
                self.changeTag = changeTag; self.pin = pin
            }
            static func follows(_ prior: Head, _ next: Head) -> Bool {
                prior.page.valid && next.page.valid && prior.version > 0 && prior.version < UInt64.max &&
                next.version == prior.version + 1 && next.token != prior.token &&
                next.page.novelID == prior.page.novelID && next.page.chapter == prior.page.chapter &&
                next.page.ruleIdentity == prior.page.ruleIdentity && next.page.contentHash != prior.page.contentHash
            }
        }
        struct VerifiedGapCheckpoint {
            let body: VerifiedBody
            fileprivate init(_ body: VerifiedBody) { self.body = body }
        }
        private static let recordType = "ManualDialogueAIReviewSmokeOperationV1"
        private let pin: IsolatedIncarnationPin
        private let novelID: String
        private let lease: () -> Bool
        private let privateAccount: () async throws -> String
        private let supportsAtomicZone: (CKRecordZone.ID) async throws -> Bool
        private let fetch: (CKRecord.ID) async throws -> CKRecord
        private let save: Save

        init(pin: IsolatedIncarnationPin, run: UUID, entitlements: [String: Any], lease: @escaping () -> Bool,
             privateAccount: @escaping () async throws -> String, supportsAtomicZone: @escaping (CKRecordZone.ID) async throws -> Bool, fetch: @escaping (CKRecord.ID) async throws -> CKRecord,
             save: @escaping Save) throws {
            guard pin.container == "iCloud.com.limuraproducts.cloudkitoperationlab", pin.environment == "Development",
                  pin.account.utf8.count == 64,
                  pin.account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] == [pin.container]
            else { throw Failure.scope }
            try AIReviewCloudBoundary.requireDevelopmentEntitlements(entitlements, containerID: pin.container)
            self.pin = pin; novelID = "synthetic-current-wire-" + run.uuidString
            self.lease = lease; self.privateAccount = privateAccount; self.supportsAtomicZone = supportsAtomicZone; self.fetch = fetch; self.save = save
        }

        private func check() async throws {
            try Task.checkCancellation()
            guard lease(), try await privateAccount() == pin.account, lease() else { throw Failure.scope }
            try Task.checkCancellation()
        }

        func headID(_ head: Head) -> CKRecord.ID {
            .init(recordName: "current-head-v1-" + AIAnalysisSnapshot.digest(
                String(head.page.novelID.utf8.count) + ":" + head.page.novelID + ":" + String(head.page.chapter)), zoneID: pin.physicalZone)
        }
        func assignmentID(_ state: State) throws -> CKRecord.ID {
            guard state.valid, let generation = state.generation else { throw Failure.invalid }
            return .init(recordName: "current-slot-" + state.slot.key + "-" + generation.uuidString, zoneID: pin.physicalZone)
        }

        func record<T: Encodable>(_ value: T, id: CKRecord.ID, preserving older: CKRecord? = nil) throws -> CKRecord {
            guard id.zoneID == pin.physicalZone, older.map({ $0.recordID == id && $0.recordType == Self.recordType }) ?? true
            else { throw Failure.scope }
            let row = older ?? CKRecord(recordType: Self.recordType, recordID: id)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(value)
            guard bytes.count <= 8192 else { throw Failure.invalid }
            row["schemaVersion"] = NSNumber(value: 1); row["payload"] = bytes
            return row
        }
        private func decode<T: Decodable>(_ row: CKRecord, id: CKRecord.ID, as: T.Type) throws -> T {
            guard row.recordID == id, row.recordType == Self.recordType, row.recordID.zoneID == pin.physicalZone,
                  row["schemaVersion"] as? NSNumber == NSNumber(value: 1),
                  let tag = row.recordChangeTag, !tag.isEmpty, tag.utf8.count <= 1024,
                  let payload = row["payload"] as? Data, payload.count <= 8192
            else { throw Failure.invalid }
            return try JSONDecoder().decode(T.self, from: payload)
        }
        private func isConflict(_ error: Error, ids: Set<CKRecord.ID>) -> Bool {
            guard let ck = error as? CKError else { return false }
            if ck.code == .serverRecordChanged { return true }
            guard ck.code == .partialFailure, let byID = ck.partialErrorsByItemID, !byID.isEmpty else { return false }
            let codes = byID.compactMap { key, value -> CKError.Code? in
                guard let id = key.base as? CKRecord.ID, ids.contains(id) else { return nil }
                return (value as? CKError)?.code
            }
            return codes.count == byID.count && codes.contains(.serverRecordChanged) &&
                codes.allSatisfy { $0 == .serverRecordChanged || $0 == .batchRequestFailed }
        }

        /// Independent read from the pointer's exact opaque immutable ID.
        /// A legacy head with no descriptor is not proof of managed text.
        func readManagedBody(page locator: Head, requireUnchangedTag: Bool = false,
                             load: (UUID) async throws -> Data) async throws -> VerifiedBody {
            guard locator.page.valid, locator.page.novelID == novelID else { throw Failure.scope }
            try await check()
            let id = headID(locator)
            let firstRow = try await fetch(id)
            let first = try decode(firstRow, id: id, as: HeadValue.self)
            guard first.head.page.valid, first.head.page.novelID == novelID,
                  first.head.page.chapter == locator.page.chapter, first.head.version > 0,
                  let descriptor = first.body, descriptor.valid,
                  first.predecessor.map({ VerifiedBody.follows($0, first.head) }) ?? (first.head.version == 1)
            else { throw Failure.invalid }
            let text = try descriptor.verified(await load(descriptor.id), as: first.head)
            try await check()
            let latestRow = try await fetch(id)
            let latest = try decode(latestRow, id: id, as: HeadValue.self)
            // Assignment-only transactions change the nonce, not the body.
            guard latest.head == first.head, latest.body == descriptor, latest.predecessor == first.predecessor,
                  let tag = latestRow.recordChangeTag, !requireUnchangedTag || tag == firstRow.recordChangeTag
            else { throw Failure.stale }
            try await check()
            return .init(head: first.head, descriptor: descriptor, text: text, predecessor: first.predecessor, changeTag: tag, pin: pin)
        }

        /// Approval selects an exact currently observed state, never an
        /// order inferred from opaque tags, UUID or body hashes. Synchronous
        /// apply follows the fresh read; the checkpoint is not delete proof.
        func adoptCurrentGapCheckpoint(approved: VerifiedBody, load: (UUID) async throws -> Data,
                                       authority: AIAnalysisRealmStore.IsolatedBodyRetirement,
                                       local: AIAnalysisRealmStore.IsolatedBodyRetirement.LocalBodyWitness,
                                       requireQuiescent: () throws -> Void,
                                       beforeCommit: (URL) throws -> Void = { _ in }) async throws -> Head {
            guard approved.pin == pin else { throw Failure.scope }
            let current = try await readManagedBody(page: approved.head, requireUnchangedTag: true, load: load)
            guard current.head == approved.head, current.descriptor == approved.descriptor,
                  current.predecessor == approved.predecessor, current.changeTag == approved.changeTag
            else { throw Failure.stale }
            return try authority.receiveGapCheckpoint(.init(current), local: local,
                requireQuiescent: requireQuiescent, beforeCommit: beforeCommit)
        }

        /// Opt-in offline managed authoring. The injected provider MUST stage
        /// a fresh immutable blob, never overwrite one. A CAS conflict is a
        /// hold: never rebase an edit or bootstrap an unadvertised head here.
        func publishManagedBody(expected: VerifiedBody, newText: String,
                                stage: (UUID, Data) async throws -> Void,
                                load: (UUID) async throws -> Data) async throws -> Head {
            let prior = expected.head
            guard expected.pin == pin, prior.page.valid, prior.page.novelID == novelID, prior.version > 0, prior.version < UInt64.max,
                  newText.utf8.count <= BodyDescriptor.maxBytes else { throw Failure.scope }
            _ = try expected.descriptor.verified(Data(expected.text.utf8), as: prior)
            let hash = ManualDialogueDetector.hash(newText)
            guard hash != prior.page.contentHash else { throw Failure.invalid }
            try await check()
            guard try await supportsAtomicZone(pin.physicalZone) else { throw Failure.scope }
            let id = headID(prior)
            let row = try await fetch(id)
            let originalTag = row.recordChangeTag
            let live = try decode(row, id: id, as: HeadValue.self)
            guard live.head == prior, live.body == expected.descriptor, live.predecessor == expected.predecessor else { throw Failure.stale }
            let next = Head(page: .init(novelID: novelID, chapter: prior.page.chapter, contentHash: hash,
                                      ruleIdentity: prior.page.ruleIdentity), version: prior.version + 1, token: UUID())
            let bytes = Data(newText.utf8)
            let descriptor = BodyDescriptor(id: UUID(), byteCount: bytes.count, digest: AIAnalysisSnapshot.digest(newText))
            try await check()
            try await stage(descriptor.id, bytes)
            _ = try descriptor.verified(await load(descriptor.id), as: next)
            try await check()
            let value = HeadValue(head: next, writeNonce: UUID(), body: descriptor, predecessor: prior)
            let outgoing = try record(value, id: id, preserving: row)
            let response: [CKRecord.ID: Result<CKRecord, Error>]
            do { response = try await save([outgoing], .ifServerRecordUnchanged, true) }
            catch { if isConflict(error, ids: [id]) { throw Failure.conflict }; throw error }
            guard Set(response.keys) == [id], let result = response[id] else { throw Failure.ambiguous }
            let saved: CKRecord
            do { saved = try result.get() }
            catch { if isConflict(error, ids: [id]) { throw Failure.conflict }; throw error }
            guard saved.recordChangeTag != originalTag, try decode(saved, id: id, as: HeadValue.self) == value
            else { throw Failure.ambiguous }
            try await check()
            return next
        }

        typealias DialogueCohort = AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort
        typealias DialogueReceiver = AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver

        /// One latest dialogue receipt per exact generation. The receipt carries
        /// membership, not the selected speaker. Each slot has an independent current row.
        private struct DialogueReceipt: Codable, Equatable {
            let head: Head
            let attempt: UUID
            let replacingRejected: UUID?
            let result: DialogueReceiver.Dialogue.Result
            let decision: DialogueReceiver.Decision
            let members: [DialogueReceiver.Member]

            init(_ cohort: DialogueCohort) {
                head = cohort.head; attempt = cohort.attempt; replacingRejected = cohort.replacingRejected
                result = cohort.result; decision = cohort.decision; members = cohort.receiptMembers
            }
            init(head: Head, attempt: UUID, replacingRejected: UUID?, result: DialogueReceiver.Dialogue.Result,
                 decision: DialogueReceiver.Decision, members: [DialogueReceiver.Member]) {
                self.head = head; self.attempt = attempt; self.replacingRejected = replacingRejected
                self.result = result; self.decision = decision; self.members = members
            }

            func checked(under expected: Head, format: DialogueReceiptFormat) throws -> Self {
                guard head == expected, replacingRejected != attempt,
                      members.count <= format.limit,
                      (result == .zero) == members.isEmpty,
                      try DialogueCohort.canonicalMembers(members, head: head) == members
                else { throw Failure.invalid }
                return self
            }
            func cohort(_ current: [State]) throws -> DialogueCohort {
                let value = DialogueCohort(version: 2, head: head, attempt: attempt, replacingRejected: replacingRejected,
                    result: result, decision: decision, receiptMembers: members, currentSlots: current)
                return try DialogueCohort.decode(value.encoded())
            }
        }

        // The existing Lab payload ceiling is 8 KiB per record. A receipt must
        // fit that exact bound, even below this cap. At most 18 records and
        // 144 KiB of payload per transaction; never shard an atomic phase.
        nonisolated static let dialogueSlotLimit = 16

        enum DialogueReceiptFormat {
            case legacyV1, compactV2
            var limit: Int { self == .legacyV1 ? IsolatedCurrentAssignmentWire.dialogueSlotLimit : 32 }
        }

        /// Reuse the exact same canonical scope and slot IDs. The compact
        /// receipt carries the page and generation once, never selected values.
        private struct CompactDialogueReceipt: Codable {
            struct Entry: Codable {
                let l: Int
                let n: Int
                let p: UUID
                let r: UInt64
                let w: UUID
                let f: String

                init(_ member: DialogueReceiver.Member) {
                    l = member.slot.location; n = member.slot.length; p = member.proposal
                    r = member.stamp.revision; w = member.stamp.writer; f = member.fingerprint
                }
                func expand(_ head: Head) -> DialogueReceiver.Member {
                    .init(slot: .init(page: head.page, location: l, length: n), proposal: p,
                          stamp: .init(revision: r, writer: w), fingerprint: f)
                }
            }

            let v: Int
            let h: Head
            let a: UUID
            let b: UUID?
            let r: DialogueReceiver.Dialogue.Result
            let d: DialogueReceiver.Decision
            let m: [Entry]

            init(_ value: DialogueReceipt) {
                v = 2; h = value.head; a = value.attempt; b = value.replacingRejected
                r = value.result; d = value.decision; m = value.members.map(Entry.init)
            }
            func expand(expected: Head) throws -> DialogueReceipt {
                guard v == 2, h == expected, m.count <= DialogueReceiptFormat.compactV2.limit else { throw Failure.invalid }
                return try DialogueReceipt(head: h, attempt: a, replacingRejected: b, result: r,
                    decision: d, members: m.map { $0.expand(h) }).checked(under: expected, format: .compactV2)
            }
        }

        private func receiptRecord(_ value: DialogueReceipt, id: CKRecord.ID, preserving row: CKRecord? = nil,
                                   format: DialogueReceiptFormat) throws -> CKRecord {
            switch format {
            case .legacyV1: return try record(value, id: id, preserving: row)
            case .compactV2: return try record(CompactDialogueReceipt(value), id: id, preserving: row)
            }
        }

        private func decodeReceipt(_ row: CKRecord, id: CKRecord.ID, expected: Head,
                                   format: DialogueReceiptFormat) throws -> DialogueReceipt {
            guard format == .compactV2 else {
                return try decode(row, id: id, as: DialogueReceipt.self).checked(under: expected, format: .legacyV1)
            }
            struct Version: Decodable { let v: Int? }
            let header = try decode(row, id: id, as: Version.self)
            if let version = header.v {
                guard version == 2 else { throw Failure.invalid }
                let value = try decode(row, id: id, as: CompactDialogueReceipt.self).expand(expected: expected)
                let canonical = try receiptRecord(value, id: id, format: .compactV2)
                guard row["payload"] as? Data == canonical["payload"] as? Data else { throw Failure.invalid }
                return value
            }
            // A valid, exact legacy payload can be read; malformed compact
            // receipts never fall back to another representation.
            let value = try decode(row, id: id, as: DialogueReceipt.self).checked(under: expected, format: .legacyV1)
            let canonical = try receiptRecord(value, id: id, format: .legacyV1)
            guard row["payload"] as? Data == canonical["payload"] as? Data else { throw Failure.invalid }
            return value
        }

        func dialogueReceiptID(_ head: Head) -> CKRecord.ID {
            .init(recordName: "current-dialogue-v1-" +
                String(headID(head).recordName.dropFirst("current-head-v1-".count)) + "-" + head.token.uuidString,
                zoneID: pin.physicalZone)
        }

        private func dialogueSlotID(_ member: DialogueReceiver.Member, _ head: Head) -> CKRecord.ID {
            .init(recordName: "current-slot-" + member.slot.key + "-" + head.token.uuidString, zoneID: pin.physicalZone)
        }

        private func fetchIfPresent(_ id: CKRecord.ID) async throws -> CKRecord? {
            do { return try await fetch(id) }
            catch let e as CKError where e.code == .unknownItem { return nil }
        }

        /// Publish against exact current records. A conflict is retryable by
        /// the caller from fresh reads, never with a partial write or stale tag.
        func publishDialogue(_ bytes: Data, under expected: Head, format: DialogueReceiptFormat = .legacyV1) async throws -> Data {
            let incoming = try DialogueCohort.decode(bytes)
            let offered = try DialogueReceipt(incoming).checked(under: expected, format: format)
            guard expected.page.novelID == novelID else { throw Failure.scope }
            let hid = headID(expected), rid = dialogueReceiptID(expected)
            _ = try receiptRecord(offered, id: rid, format: format) // preflight the actual receipt payload size
            try await check()
            guard try await supportsAtomicZone(pin.physicalZone) else { throw Failure.scope }
            let headRow = try await fetch(hid)
            let initialHeadTag = headRow.recordChangeTag
            let live = try decode(headRow, id: hid, as: HeadValue.self)
            guard live.head == expected else { throw Failure.stale }
            guard live.body?.valid == true,
                  live.predecessor.map({ VerifiedBody.follows($0, expected) }) ?? (expected.version == 1)
            else { throw Failure.invalid }
            let receiptRow = try await fetchIfPresent(rid)
            let priorReceiptTag = receiptRow?.recordChangeTag
            let prior = try receiptRow.map { try decodeReceipt($0, id: rid, expected: expected, format: format) }
            var decision = offered.decision
            if let prior {
                if prior.attempt == offered.attempt {
                    guard prior.members == offered.members, prior.replacingRejected == offered.replacingRejected,
                          prior.result == offered.result else { throw Failure.invalid }
                    if prior.decision != .pending {
                        guard offered.decision == .pending || offered.decision == prior.decision else { throw Failure.conflict }
                        decision = prior.decision
                    }
                } else {
                    guard prior.decision == .rejected, offered.replacingRejected == prior.attempt else { throw Failure.conflict }
                }
            } else { guard offered.replacingRejected == nil else { throw Failure.stale } }

            var slots: [State] = []
            var stagedStates: [State] = []
            var stagedSlots: [(id: CKRecord.ID, oldTag: String?, row: CKRecord)] = []
            for (member, state) in zip(offered.members, incoming.currentSlots) {
                try await check()
                let id = dialogueSlotID(member, expected)
                let row = try await fetchIfPresent(id)
                let priorTag = row?.recordChangeTag
                let stored = try row.map { try decode($0, id: id, as: State.self) }
                if let stored, try assignmentID(stored) != id { throw Failure.invalid }
                // Once settled, a late pending delivery must not synthesize
                // its old proposal at an absent or changed current slot.
                let selected: State
                if decision != .pending, case .candidate = state.value {
                    guard let stored else { throw Failure.stale }
                    selected = stored
                } else { selected = try State.join(stored, state) }
                guard member.matches(selected, decision: decision), selected.generation == expected.token else { throw Failure.conflict }
                slots.append(selected)
                if stored != selected {
                    stagedStates.append(selected)
                    stagedSlots.append((id, priorTag, try record(selected, id: id, preserving: row)))
                }
            }
            let cohort = DialogueCohort(version: 2, head: expected, attempt: offered.attempt, replacingRejected: offered.replacingRejected,
                result: offered.result, decision: decision, receiptMembers: offered.members, currentSlots: slots)
            let expectedBytes = try cohort.encoded()
            let next = HeadValue(head: expected, writeNonce: UUID(), body: live.body, predecessor: live.predecessor)
            let changedReceipt = prior != DialogueReceipt(cohort)
            var batch = [try record(next, id: hid, preserving: headRow)]
            if changedReceipt { batch.append(try receiptRecord(DialogueReceipt(cohort), id: rid, preserving: receiptRow, format: format)) }
            batch.append(contentsOf: stagedSlots.map(\.row))
            try await check()
            let ids = Set(batch.map(\.recordID))
            let response: [CKRecord.ID: Result<CKRecord, Error>]
            do { response = try await save(batch, .ifServerRecordUnchanged, true) }
            catch { if isConflict(error, ids: ids) { throw Failure.conflict }; throw error }
            guard Set(response.keys) == ids else { throw Failure.ambiguous }
            let failures = response.values.compactMap { if case .failure(let e) = $0 { return e }; return nil }
            if !failures.isEmpty {
                if failures.count == ids.count, failures.contains(where: { ($0 as? CKError)?.code == .serverRecordChanged }),
                   failures.allSatisfy({ error in
                       let code = (error as? CKError)?.code
                       return code == .serverRecordChanged || code == .batchRequestFailed
                   }) { throw Failure.conflict }
                throw Failure.ambiguous
            }
            try await check()
            guard let savedHead = try response[hid]?.get(), savedHead.recordChangeTag != initialHeadTag,
                  try decode(savedHead, id: hid, as: HeadValue.self) == next else { throw Failure.ambiguous }
            if changedReceipt {
                guard let savedReceipt = try response[rid]?.get(), savedReceipt.recordChangeTag != priorReceiptTag,
                      try decodeReceipt(savedReceipt, id: rid, expected: expected, format: format) == DialogueReceipt(cohort)
                else { throw Failure.ambiguous }
            }
            for (entry, state) in zip(stagedSlots, stagedStates) {
                guard let saved = try response[entry.id]?.get(), saved.recordChangeTag != entry.oldTag,
                      try decode(saved, id: entry.id, as: State.self) == state else { throw Failure.ambiguous }
            }
            return expectedBytes
        }

        /// Read a complete point-in-time cohort through fixed IDs only. The
        /// head tag changes for every managed write, including standalone slots.
        /// A missing record or racing head leaves the receiver and ACK untouched.
        func receiveDialogue(under expected: Head, into receiver: DialogueReceiver,
                             format: DialogueReceiptFormat = .legacyV1, validate: (Data) throws -> Void = { _ in },
                             acknowledge: (String) throws -> Void) async throws {
            guard expected.page.valid, expected.page.novelID == novelID else { throw Failure.scope }
            try await check()
            let hid = headID(expected), rid = dialogueReceiptID(expected)
            let first = try await fetch(hid)
            let firstTag = first.recordChangeTag
            let live = try decode(first, id: hid, as: HeadValue.self)
            guard live.head == expected else { throw Failure.stale }
            guard live.body?.valid == true,
                  live.predecessor.map({ VerifiedBody.follows($0, expected) }) ?? (expected.version == 1)
            else { throw Failure.invalid }
            let receipt = try decodeReceipt(await fetch(rid), id: rid, expected: expected, format: format)
            var slots: [State] = []
            for member in receipt.members {
                try await check()
                let id = dialogueSlotID(member, expected)
                let value = try decode(await fetch(id), id: id, as: State.self)
                guard try assignmentID(value) == id else { throw Failure.invalid }
                slots.append(value)
            }
            let bytes = try receipt.cohort(slots).encoded()
            try await check()
            let last = try await fetch(hid)
            guard firstTag == last.recordChangeTag,
                  try decode(last, id: hid, as: HeadValue.self) == live else { throw Failure.stale }
            try await check()
            try validate(bytes)
            try receiver.receive({ bytes }, acknowledge: acknowledge)
        }


        typealias PeopleEnvelope = AIAnalysisRealmStore.IsolatedCurrentPhase.Envelope
        typealias Birth = AIAnalysisRealmStore.IsolatedCurrentPhase.Birth
        private struct PeopleReceipt: Codable, Equatable {
            let head: Head
            let attempt: UUID
            let result: PeopleEnvelope.Result
            let decision: DialogueReceiver.Decision
            let births: [UUID]
            let references: [UUID]
            let fingerprint: String
        }
        private struct BirthRecord: Codable, Equatable {
            let head: Head
            let attempt: UUID
            let birth: Birth
        }

        func peopleReceiptID(_ head: Head) -> CKRecord.ID {
            .init(recordName: "current-people-v1-" +
                String(headID(head).recordName.dropFirst("current-head-v1-".count)) + "-" + head.token.uuidString,
                zoneID: pin.physicalZone)
        }
        func personBirthID(_ id: UUID) -> CKRecord.ID {
            .init(recordName:"current-person-birth-v1-"+id.uuidString,zoneID:pin.physicalZone)
        }
        private func peopleSource(_ data: Data, expected: Head) throws -> (PeopleReceipt, [BirthRecord]) {
            let packet=try DialogueReceiver.Envelope.decode(data)
            guard packet.head==expected,packet.dialogue==nil,let raw=packet.people,let decision=packet.peopleDecision else{throw Failure.invalid}
            let envelope=try PeopleEnvelope.decode(raw)
            guard envelope.phase == .people,envelope.replacingRejected==nil,envelope.births.count<=1,
                  envelope.references.count<=16 else{throw Failure.invalid}
            return (.init(head:expected,attempt:envelope.attempt,result:envelope.result,decision:decision,
                births:envelope.births.map(\.id),references:envelope.references,fingerprint:DialogueReceiver.digest(raw)),
                envelope.births.map{.init(head:expected,attempt:envelope.attempt,birth:$0)})
        }
        private func checkedPeople(_ receipt: PeopleReceipt, expected: Head) throws -> PeopleReceipt {
            guard receipt.head==expected, receipt.births.count<=1,receipt.references.count<=16,
                  Set(receipt.births+receipt.references).count==receipt.births.count+receipt.references.count,
                  (receipt.result == .zero) == (receipt.births.isEmpty && receipt.references.isEmpty),
                  receipt.references == receipt.references.sorted(by:{$0.uuidString<$1.uuidString}),
                  receipt.fingerprint.utf8.count==64,
                  receipt.fingerprint.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}) else{throw Failure.invalid}
            return receipt
        }
        private func reconstructPeople(_ receipt: PeopleReceipt, births: [BirthRecord]) throws -> Data {
            guard births.map({$0.birth.id})==receipt.births,
                  births.allSatisfy({$0.head==receipt.head && $0.attempt==receipt.attempt}) else {throw Failure.invalid}
            let raw=try PeopleEnvelope(version:1,head:receipt.head,phase:.people,attempt:receipt.attempt,
                result:receipt.result,births:births.map(\.birth),references:receipt.references,replacingRejected:nil).encoded()
            guard DialogueReceiver.digest(raw)==receipt.fingerprint else{throw Failure.invalid}
            return try DialogueReceiver.Envelope(version:1,head:receipt.head,people:raw,peopleDecision:receipt.decision,
                dialogue:nil,dialogueDecision:nil).encoded()
        }
        /// One birth and its one latest extraction receipt are atomic with the
        /// same exact page head as dialogue. Mutable person data uses a separate
        /// owned path; never reconstruct birth data from later manual changes.
        func publishPeople(_ bytes: Data, under expected: Head) async throws -> Data {
            guard expected.page.valid,expected.page.novelID==novelID else{throw Failure.scope}
            let (offered,births)=try peopleSource(bytes,expected:expected)
            _=try checkedPeople(offered,expected:expected)
            _=try reconstructPeople(offered,births:births)
            let hid=headID(expected),rid=peopleReceiptID(expected)
            _=try record(offered,id:rid)
            for birth in births {_=try record(birth,id:personBirthID(birth.birth.id))}
            try await check()
            guard try await supportsAtomicZone(pin.physicalZone) else{throw Failure.scope}
            let headRow=try await fetch(hid),headTag=headRow.recordChangeTag
            let live=try decode(headRow,id:hid,as:HeadValue.self)
            guard live.head==expected,live.body?.valid==true,
                  live.predecessor.map({VerifiedBody.follows($0,expected)}) ?? (expected.version==1) else{throw Failure.stale}
            let receipt=try await fetchIfPresent(rid),receiptTag=receipt?.recordChangeTag
            let prior=try receipt.map{try checkedPeople(decode($0,id:rid,as:PeopleReceipt.self),expected:expected)}
            var decision=offered.decision
            if let prior {
                guard prior.attempt==offered.attempt,prior.births==offered.births,prior.references==offered.references,
                      prior.fingerprint==offered.fingerprint,prior.result==offered.result else{throw Failure.conflict}
                if prior.decision != .pending {
                    guard offered.decision == .pending || offered.decision==prior.decision else{throw Failure.conflict}
                    decision=prior.decision
                }
            }
            let next=PeopleReceipt(head:expected,attempt:offered.attempt,result:offered.result,decision:decision,
                births:offered.births,references:offered.references,fingerprint:offered.fingerprint)
            let nextHead=HeadValue(head:expected,writeNonce:UUID(),body:live.body,predecessor:live.predecessor)
            var batch=[try record(nextHead,id:hid,preserving:headRow)]
            if prior != next {batch.append(try record(next,id:rid,preserving:receipt))}
            var created: BirthRecord?
            for birth in births {
                let id=personBirthID(birth.birth.id)
                try await check()
                let row=try await fetchIfPresent(id)
                if let row {
                    guard prior != nil,try decode(row,id:id,as:BirthRecord.self)==birth else{throw Failure.conflict}
                } else {
                    guard prior==nil else{throw Failure.stale}
                    batch.append(try record(birth,id:id));created=birth
                }
            }
            let ids=Set(batch.map(\.recordID))
            try await check()
            let result:[CKRecord.ID:Result<CKRecord,Error>]
            do {result=try await save(batch,.ifServerRecordUnchanged,true)}
            catch {if isConflict(error,ids:ids){throw Failure.conflict};throw error}
            guard Set(result.keys)==ids else{throw Failure.ambiguous}
            let errors=result.values.compactMap{if case .failure(let e)=$0{return e};return nil}
            let failures=errors.compactMap{($0 as? CKError)?.code.rawValue}
            guard failures.count==errors.count else{throw Failure.ambiguous}
            if !failures.isEmpty {
                let conflict=CKError.Code.serverRecordChanged.rawValue, batchFailed=CKError.Code.batchRequestFailed.rawValue
                if failures.count==ids.count,failures.contains(conflict),failures.allSatisfy({$0==conflict || $0==batchFailed}){throw Failure.conflict}
                throw Failure.ambiguous
            }
            try await check()
            guard let confirmedHead=try result[hid]?.get(),confirmedHead.recordChangeTag != headTag,
                  try decode(confirmedHead,id:hid,as:HeadValue.self)==nextHead else{throw Failure.ambiguous}
            if prior != next {
                guard let confirmed=try result[rid]?.get(),confirmed.recordChangeTag != receiptTag,
                      try decode(confirmed,id:rid,as:PeopleReceipt.self)==next else{throw Failure.ambiguous}
            }
            if let created {
                let id=personBirthID(created.birth.id)
                guard let confirmed=try result[id]?.get(),try decode(confirmed,id:id,as:BirthRecord.self)==created
                else{throw Failure.ambiguous}
            }
            return try reconstructPeople(next,births:births)
        }

        func receivePeople(under expected: Head, into receiver: DialogueReceiver,
                           validate: (Data) throws -> Void = {_ in}, acknowledge:(String)throws->Void) async throws {
            guard expected.page.valid,expected.page.novelID==novelID else{throw Failure.scope}
            try await check()
            let hid=headID(expected),rid=peopleReceiptID(expected)
            let before=try await fetch(hid),tag=before.recordChangeTag
            let live=try decode(before,id:hid,as:HeadValue.self)
            guard live.head==expected,live.body?.valid==true,
                  live.predecessor.map({VerifiedBody.follows($0,expected)}) ?? (expected.version==1) else{throw Failure.stale}
            let receipt=try checkedPeople(decode(await fetch(rid),id:rid,as:PeopleReceipt.self),expected:expected)
            var births:[BirthRecord]=[]
            for uuid in receipt.births {
                try await check()
                let id=personBirthID(uuid)
                births.append(try decode(await fetch(id),id:id,as:BirthRecord.self))
            }
            let packet=try reconstructPeople(receipt,births:births)
            try await check()
            let after=try await fetch(hid)
            guard tag==after.recordChangeTag,try decode(after,id:hid,as:HeadValue.self)==live else{throw Failure.stale}
            try await check()
            try validate(packet)
            try receiver.receive({packet},acknowledge:acknowledge)
        }

        /// Includes a genuinely changing head field in every assignment CAS;
        /// the backend must perform one atomic same-zone conditional save.
        /// Conflict retries reread both exact records, never accept generic
        /// overwrites. Missing head/deletion/unknown results do not retry.
        func commit(_ offered: State, under expected: Head) async throws -> State {
            guard offered.slot.page == expected.page, expected.page.valid, expected.version > 0,
                  offered.slot.page.novelID == novelID, offered.generation == expected.token
            else { throw Failure.scope }
            try await check()
            guard try await supportsAtomicZone(pin.physicalZone) else { throw Failure.scope }
            let hid = headID(expected), sid = try assignmentID(offered)
            for _ in 0..<3 {
                try await check()
                let headRow = try await fetch(hid)
                let oldTag = headRow.recordChangeTag
                let live = try decode(headRow, id: hid, as: HeadValue.self)
                guard live.head == expected else { throw Failure.stale }
                guard live.body?.valid ?? true else { throw Failure.invalid }
                let assignmentRow: CKRecord?
                do { assignmentRow = try await fetch(sid) }
                catch let e as CKError where e.code == .unknownItem { assignmentRow = nil }
                let existing = try assignmentRow.map { try decode($0, id: sid, as: State.self) }
                if let existing, try assignmentID(existing) != sid { throw Failure.invalid }
                let joined = try State.join(existing, offered)
                let next = HeadValue(head: expected, writeNonce: UUID(), body: live.body, predecessor: live.predecessor)
                let newHead = try record(next, id: hid, preserving: headRow)
                let newState = try record(joined, id: sid, preserving: assignmentRow)
                try await check()
                let ids: Set<CKRecord.ID> = [hid, sid]
                let response: [CKRecord.ID: Result<CKRecord, Error>]
                do { response = try await save([newHead, newState], .ifServerRecordUnchanged, true) }
                catch {
                    if isConflict(error, ids: ids) { continue }
                    throw error
                }
                guard Set(response.keys) == ids else { throw Failure.ambiguous }
                var failures: [CKError.Code] = []
                var count = 0
                for result in response.values {
                    if case .failure(let error) = result { count += 1; if let code = (error as? CKError)?.code { failures.append(code) } }
                }
                if count != 0 {
                    if count == ids.count, failures.count == count, failures.contains(.serverRecordChanged),
                       failures.allSatisfy({ $0 == .serverRecordChanged || $0 == .batchRequestFailed }) { continue }
                    throw Failure.ambiguous
                }
                try await check()
                guard let savedHead = try response[hid]?.get(), let savedState = try response[sid]?.get(), savedHead.recordChangeTag != oldTag,
                      try decode(savedHead, id: hid, as: HeadValue.self) == next,
                      try decode(savedState, id: sid, as: State.self) == joined else { throw Failure.ambiguous }
                return joined
            }
            throw Failure.conflict
        }
    }
}
#endif
