import Foundation
import RealmSwift
#if DEBUG && targetEnvironment(simulator)
import CloudKit
#endif
#if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
import IceCream
import CryptoKit
#endif

enum AIAnalysisRealmStore {
    struct AutoAssignment:Codable,Equatable {let id:String,updated:Date,personID:String,chapter:Int,hash:String,location:Int,length:Int}
    struct AutoRunSummary:Identifiable {let id:String,first:Int,last:Int,applied:Int,cancelled:Bool}
    static let pendingState = "pending"
    static let rejectedState = "rejected"

    static func pendingPhaseID(novelID:String,chapter:Int,contentHash:String,rule:String,mode:AIAnalysisMode)->String {
        AIAnalysisSnapshot.digest(novelID+"|\(chapter)|"+contentHash+"|"+rule+"|"+mode.rawValue)
    }

    static func hasPendingPhase(realm:Realm,snapshot:AIAnalysisSnapshot,rule:String,mode:AIAnalysisMode)->Bool {
        let id=pendingPhaseID(novelID:snapshot.novelID,chapter:snapshot.chapter,contentHash:snapshot.hash,rule:rule,mode:mode)
        guard let value=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:id) else{return false}
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if IsolatedAuthoredEnrollment.hasMarker(realm, novel: snapshot.novelID, chapter: snapshot.chapter) {
            let page = AIReviewCloudBoundary.PageProof(novelID: snapshot.novelID, chapter: snapshot.chapter,
                contentHash: snapshot.hash, ruleIdentity: rule)
            guard let token = snapshot.authoredGeneration,
                  (try? IsolatedBodyRetirement.enrolledCurrentHead(realm: realm, page: page).token) == token else { return false }
        }
        #endif
        return value.disposition != rejectedState && currentReceipt(realm: realm, receipt: value)
    }

    static func currentReceipt(realm: Realm, receipt: RealmManualDialogueAIPhaseReceipt) -> Bool {
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if IsolatedAuthoredEnrollment.hasMarker(realm, novel: receipt.novelID, chapter: receipt.chapter) {
            let page = AIReviewCloudBoundary.PageProof(novelID: receipt.novelID, chapter: receipt.chapter,
                contentHash: receipt.contentHash, ruleIdentity: receipt.ruleIdentity)
            guard let head = try? IsolatedBodyRetirement.enrolledCurrentHead(realm: realm, page: page),
                  let body = DialogueRuleStore.persistedStory(realm: realm, novelID: receipt.novelID, chapter: receipt.chapter),
                  ManualDialogueDetector.hash(body.content) == page.contentHash,
                  DialogueRuleStore.configured(realm: realm, novelID: receipt.novelID)?.rawValue == page.ruleIdentity else { return false }
            return (try? IsolatedBodyRetirement.owns(realm: realm, key: receipt.id, head: head)) == true
        }
        #endif
        return true
    }

    static func pendingReviewChapters(realm: Realm, novel: String) -> [Int] {
        let rows = realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@ AND disposition = %@", novel,pendingState)
        return Set(rows.filter { currentReceipt(realm: realm, receipt: $0) }.map(\.chapter)).sorted()
    }

    private static func ids<S:Sequence>(_ values:S)throws->String where S.Element==String {
        String(decoding:try JSONEncoder().encode(Set(values).sorted()),as:UTF8.self)
    }
    private static func ids(_ json:String)throws->[String] {try JSONDecoder().decode([String].self,from:Data(json.utf8))}

    /// Materialization for the new local workflow, not a migration of saved
    /// review files. The caller commits rows and receipts in one transaction.
    static func materializeLocalPending(realm:Realm,draft:AIBatchDraft)throws {
        guard !RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale}
        try materializePending(realm:realm,draft:draft)
    }
    #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
    static func materializeIsolatedPending(realm:Realm,draft:AIBatchDraft)throws {
        guard IsolatedCurrentStateFixture.permits(realm) else{throw AIAnalysisError.stale}
        try materializePending(realm:realm,draft:draft)
    }
    #endif
    private static func materializePending(realm:Realm,draft:AIBatchDraft)throws {
        guard realm.isInWriteTransaction,draft.autoRunID==nil,
              draft.reviewAdoptionID==nil,draft.completedPages>0 else{throw AIAnalysisError.stale}
        let rule=try batchRule(realm:realm,novelID:draft.novelID,allowUnconfigured:!draft.phases.infersSpeakers)
        guard rule==draft.ruleIdentity else{throw AIAnalysisError.stale}
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if draft.pages.prefix(draft.completedPages).contains(where: {
            IsolatedAuthoredEnrollment.hasMarker(realm, novel: draft.novelID, chapter: $0.chapter)
        }) { try draft.validateStructure() }
        #endif
        for page in draft.pages.prefix(draft.completedPages) {
            let current=try snapshot(realm:realm,novelID:draft.novelID,chapter:page.chapter)
            guard current.hash==page.source.hash,current.quotes==page.source.quotes,
                  current.authoredGeneration==page.source.authoredGeneration else{throw AIAnalysisError.stale}
            #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
            let managed = try IsolatedAuthoredEnrollment.aiContext(realm, snapshot: current, rule: rule)
            let run = draft.localPendingRunID.flatMap(UUID.init(uuidString:))
            if managed != nil && run == nil { throw AIAnalysisError.stale }
            #endif
            func canPublish(_ mode: AIAnalysisMode) -> Bool {
                if hasPendingPhase(realm: realm, snapshot: current, rule: rule, mode: mode) { return false }
                // A discarded response may be replayed after an interruption.
                // A finalized exact attempt is not permission to recreate its people.
                let key = pendingPhaseID(novelID:draft.novelID,chapter:page.chapter,contentHash:current.hash,rule:rule,mode:mode)
                if let runID=draft.localPendingRunID,
                   let row=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:key),
                   row.runID==runID,currentReceipt(realm:realm,receipt:row) {return false}
                return true
            }
            #if DEBUG && targetEnvironment(simulator)
            func replacement(for row: RealmManualDialogueAIPhaseReceipt, head: IsolatedBodyRetirement.Head) throws -> UUID? {
                guard let prior = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: row.id),
                      try IsolatedBodyRetirement.owns(realm: realm, key: row.id, head: head) else { return nil }
                guard prior.disposition == rejectedState, let id = UUID(uuidString: prior.runID) else { throw AIAnalysisError.stale }
                return id
            }
            #endif
            func receipt(_ mode:AIAnalysisMode)->RealmManualDialogueAIPhaseReceipt {
                let row=RealmManualDialogueAIPhaseReceipt()
                row.id=pendingPhaseID(novelID:draft.novelID,chapter:page.chapter,contentHash:current.hash,rule:rule,mode:mode)
                row.novelID=draft.novelID;row.runID=draft.localPendingRunID ?? "";row.chapter=page.chapter;row.contentHash=current.hash;row.ruleIdentity=rule;row.phase=mode.rawValue
                return row
            }
            if draft.phases.extractsPeople,let candidates=page.newPeople,canPublish(.people) {
                let row=receipt(.people)
                #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                var managedBirths: [IsolatedCurrentPhase.Birth] = []
                #endif
                var evidence=page.existingDetections ?? []
                var supported=evidence.compactMap{item in
                    current.people.contains(where:{$0.id==item.personID}) ? item.personID:nil
                }
                let source=try AIBatchDraft.source(page.source,voiceCandidates:page.extractionVoices ?? [])
                for candidate in candidates where draft.isAccepted(candidate.id) {
                    let name=draft.provisionalName(candidate)
                    if let already=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:candidate.id) {
                        guard already.novelID==draft.novelID,!already.isDeleted,already.aiReviewState != rejectedState else{continue}
                        supported.append(already.id);evidence.append(.init(personID:already.id,name:candidate.name,evidence:candidate.evidence,recommendation:nil,reason:nil));continue
                    }
                    let active=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != %@",draft.novelID,rejectedState)
                    let people=try active.map{AIAnalysisPerson(id:$0.id,name:$0.name,speakerID:$0.speakerID,aliases:try CharacterAliases.decode($0.aliasesJSON,canonical:$0.name))}
                    let matches=AIPersonMatching.exact(name,in:Array(people))
                    if !matches.isEmpty {if matches.count==1{let match=matches[0];supported.append(match.id);evidence.append(.init(personID:match.id,name:candidate.name,evidence:candidate.evidence,recommendation:nil,reason:nil))};continue}
                    let person=RealmManualDialoguePerson();person.id=candidate.id;person.novelID=draft.novelID;person.name=name
                    person.aiReviewState=pendingState;person.aiReviewOrigin=row.id
                    #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                    if let run, managed != nil { person.aiReviewOrigin = row.id + ":" + run.uuidString }
                    #endif
                    person.aliasesJSON=try CharacterAliases.encode(draft.provisionalAliases(candidate),canonical:name)
                    if let voice=draft.personVoices?[candidate.id],hasValidSpeechSetting(voice,realm:realm){person.speakerID=voice}
                    else if draft.personVoices?[candidate.id]==nil,let voice=candidate.recommendedVoice {
                        let proposal=AIPersonProposal(id:candidate.id,name:candidate.name,evidence:candidate.evidence,selectedVoice:voice)
                        person.speakerID=(try? checkedVoice(voice,proposal:proposal,snapshot:source,realm:realm)) ?? ""
                    }
                    if let manual=draft.personAvatars?[candidate.id]{person.avatarStyleJSON=manual}
                    else if let style=candidate.avatarStyle{person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(style),as:UTF8.self)}
                    #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                    if managed != nil {
                        guard let id = UUID(uuidString: person.id) else { throw AIAnalysisError.stale }
                        managedBirths.append(.init(id: id, name: name,
                            aliases: try CharacterAliases.decode(person.aliasesJSON, canonical: name),
                            avatar: ManualDialogueAvatarStyle.decode(person.avatarStyleJSON)))
                    }
                    #endif
                    realm.add(person);supported.append(person.id)
                    evidence.append(.init(personID:person.id,name:candidate.name,evidence:candidate.evidence,recommendation:nil,reason:candidate.voiceReason))
                }
                row.personIDsJSON=try ids(supported)
                row.evidenceJSON=String(decoding:try JSONEncoder().encode(evidence),as:UTF8.self)
                #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                if let managed, let run {
                    let births = Set(managedBirths.map(\.id))
                    let unique = Set(supported)
                    let references = try unique.map { id -> UUID in
                        guard let uuid = UUID(uuidString: id) else { throw AIAnalysisError.stale }; return uuid
                    }.filter { !births.contains($0) }
                    #if targetEnvironment(simulator)
                    let replaces = try replacement(for: row, head: managed.head)
                    #else
                    let replaces: UUID? = nil
                    #endif
                    let envelope = IsolatedCurrentPhase.Envelope(version: 1, head: managed.head, phase: .people,
                        attempt: run, result: unique.isEmpty ? .zero : .people, births: managedBirths,
                        references: references, replacingRejected: replaces)
                    let bytes = try envelope.encoded()
                    IsolatedBodyRetirement.claim(realm: realm, key: row.id, head: managed.head,
                        envelopeDigest: AIAnalysisSnapshot.digest(String(decoding: bytes, as: UTF8.self)), replacingRejected: replaces)
                }
                #endif
                realm.add(row,update:.modified) // even a successful empty response
            }
            if draft.phases.infersSpeakers,page.dialogue != nil,canPublish(.dialogue) {
                let row=receipt(.dialogue)
                var people:[String]=[],assignments:[String]=[]
                #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                var managedOwners: [String: String] = [:]
                #if targetEnvironment(simulator)
                var managedStates: [AIReviewCloudBoundary.CurrentAssignment.State] = []
                #endif
                #endif
                let slots=Dictionary(uniqueKeysWithValues:current.quotes.map{($0.id,$0)})
                for proposal in draft.effectiveQuotes(page) where draft.mayApply(proposal) {
                    guard let personID=proposal.personID,let quote=slots[proposal.id],!current.protects(quote.range),
                          let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
                          person.novelID==draft.novelID,!person.isDeleted,person.aiReviewState != rejectedState,
                          realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:autoGuardID(novelID:draft.novelID,chapter:page.chapter,hash:current.hash,range:quote.range))==nil else{continue}
                    #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                    if let managed {
                        let slot = AIReviewCloudBoundary.CurrentAssignment.Slot(page: managed.head.page,
                            location: quote.range.location, length: quote.range.length)
                        if let previous = try managed.store.getInsideWrite(slot, head: managed.head) {
                            switch previous.value {
                            case .rejection, .candidate(_, _, true): break
                            default: continue // Includes a manual clear with no ordinary row.
                            }
                        }
                        let proposalID = UUID()
                        let state = try managed.store.editInsideWrite(slot, .propose(proposalID, .person(personID)),
                            writer: managed.writer, head: managed.head)
                        #if targetEnvironment(simulator)
                        managedStates.append(state)
                        #endif
                        let id = try managed.store.rowIDInsideWrite(slot, head: managed.head)
                        managedOwners[id] = proposalID.uuidString
                        people.append(personID); assignments.append(id)
                        continue
                    }
                    #endif
                    let assignment=RealmManualDialogueAssignment()
                    assignment.novelID=draft.novelID;assignment.chapterNumber=page.chapter;assignment.contentHash=current.hash
                    assignment.location=quote.range.location;assignment.length=quote.range.length;assignment.kind="person";assignment.personID=personID
                    assignment.aiReviewState=pendingState;assignment.aiReviewOrigin=row.id
                    try FixedChapterDialogueAssignments.append(realm,[assignment]);people.append(personID);assignments.append(assignment.id)
                }
                row.assignmentIDsJSON=try ids(assignments);row.personIDsJSON=try ids(people)
                #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                if let managed, let run {
                    if assignments.isEmpty {
                        _ = try IsolatedCurrentPhase.Envelope(version: 1, head: managed.head, phase: .dialogue,
                            attempt: run, result: .zero, births: [], references: [], replacingRejected: nil).encoded()
                    }
                    row.projectedAssignmentOwnersJSON = String(decoding: try JSONEncoder().encode(managedOwners), as: UTF8.self)
                    #if targetEnvironment(simulator)
                    let replaces = try replacement(for: row, head: managed.head)
                    let bytes = try IsolatedAuthoredPhaseReceiver.Dialogue(attempt: run,
                        result: managedStates.isEmpty ? .zero : .assignments,
                        proposals: managedStates, replacingRejected: replaces).bytes(head: managed.head)
                    try IsolatedBodyRetirement.claimSlotMembers(realm: realm, key: row.id, head: managed.head,
                        envelopeDigest: IsolatedAuthoredPhaseReceiver.digest(bytes), replacingRejected: replaces,
                        members: managedStates.map(IsolatedAuthoredPhaseReceiver.Member.init(proposal:)))
                    #else
                    IsolatedBodyRetirement.claim(realm: realm, key: row.id, head: managed.head)
                    #endif
                }
                #endif
                realm.add(row,update:.modified)
            }
        }
    }

    struct LocalEvidence:Identifiable {
        let id:String,receiptID:String,chapter:Int,detection:AIBatchExistingDetection
        let canAdoptVoice:Bool
        let voiceLabel:String?
    }
    static func localEvidence(realm:Realm,novelID:String)->[LocalEvidence] {
        let receipts=realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@ AND phase = %@ AND disposition = %@",novelID,AIAnalysisMode.people.rawValue,pendingState).sorted(byKeyPath:"chapter")
        let labels=RealmSpeakerSetting.selectionLabels(realm:realm)
        return receipts.filter { currentReceipt(realm: realm, receipt: $0) }.flatMap{row in
            let evidence=(try? JSONDecoder().decode([AIBatchExistingDetection].self,from:Data(row.evidenceJSON.utf8))) ?? []
            return evidence.enumerated().compactMap{(index,item) -> LocalEvidence? in
                guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:item.personID),
                      !person.isDeleted,person.aiReviewState != rejectedState,person.novelID==novelID else{return nil}
                return LocalEvidence(id:row.id+"-\(index)",receiptID:row.id,chapter:row.chapter,detection:item,
                                     canAdoptVoice:item.recommendation != nil && !hasValidSpeechSetting(person.speakerID,realm:realm),
                                     voiceLabel:item.recommendation.flatMap{labels[$0.speakerID]})
            }
        }
    }
    @discardableResult static func adoptLocalVoice(realm:Realm,novelID:String,receiptID:String,personID:String)throws->Bool {
        guard realm.isInWriteTransaction,!RealmUtil.IsUseCloudRealm(),
              let row=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receiptID),
              row.novelID==novelID,row.disposition==pendingState,row.phase==AIAnalysisMode.people.rawValue,
              currentReceipt(realm: realm, receipt: row),
              let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),
              !person.isDeleted,person.aiReviewState != rejectedState,person.novelID==novelID else{throw AIAnalysisError.stale}
        guard !hasValidSpeechSetting(person.speakerID,realm:realm) else{return false}
        let rows=try JSONDecoder().decode([AIBatchExistingDetection].self,from:Data(row.evidenceJSON.utf8))
        let current=try snapshot(realm:realm,novelID:novelID,chapter:row.chapter)
        guard current.hash==row.contentHash,row.ruleIdentity==(try batchRule(realm:realm,novelID:novelID,allowUnconfigured:true)),
              let item=rows.first(where:{$0.personID==personID && $0.recommendation != nil}),
              let choice=item.recommendation,current.content.contains(item.evidence),item.evidence.contains(item.name) else{throw AIAnalysisError.stale}
        let proposal=AIPersonProposal(id:personID,name:item.name,evidence:item.evidence,selectedVoice:choice)
        person.speakerID=try checkedVoice(choice,proposal:proposal,snapshot:current,realm:realm)
        person.updatedDate=Date()
        return true
    }

    /// Only pending rows are mutable through review. Rejection is recorded
    /// separately from Realm/iCloud deletion and releases this phase for an
    /// explicit retry; other active origins and references keep a person alive.
    static func settleLocalPending(realm:Realm,novelID:String,chapters:Set<Int>,accept:Bool)throws {
        guard !RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale}
        try settlePending(realm:realm,novelID:novelID,chapters:chapters,accept:accept)
    }
    #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
    static func settleIsolatedPending(realm:Realm,novelID:String,chapters:Set<Int>,accept:Bool)throws {
        guard IsolatedCurrentStateFixture.permits(realm) else{throw AIAnalysisError.stale}
        try settlePending(realm:realm,novelID:novelID,chapters:chapters,accept:accept)
    }
    #endif
    private static func settlePending(realm:Realm,novelID:String,chapters:Set<Int>,accept:Bool,
                                      selecting: @escaping (RealmManualDialogueAIPhaseReceipt) -> Bool = { _ in true })throws {
        guard realm.isInWriteTransaction else{throw AIAnalysisError.stale}
        let all=realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@",novelID)
        let selected=all.filter{chapters.contains($0.chapter) && $0.disposition==pendingState &&
            currentReceipt(realm: realm, receipt: $0) && selecting($0)}
        var candidates=Set<String>()
        for receipt in selected {
            let affected=try ids(receipt.personIDsJSON)
            let assignments=try ids(receipt.assignmentIDsJSON)
            let projectedOwners:[String:String]=receipt.projectedAssignmentOwnersJSON.isEmpty ? [:]:try JSONDecoder().decode([String:String].self,from:Data(receipt.projectedAssignmentOwnersJSON.utf8))
            guard Set(projectedOwners.keys).isSubset(of:Set(assignments)),
                  projectedOwners.values.allSatisfy({UUID(uuidString:$0) != nil}) else{throw AIAnalysisError.stale}
            if accept {
                let current=try snapshot(realm:realm,novelID:novelID,chapter:receipt.chapter)
                let rule=try batchRule(realm:realm,novelID:novelID,allowUnconfigured:receipt.phase==AIAnalysisMode.people.rawValue)
                guard current.hash==receipt.contentHash,rule==receipt.ruleIdentity else{throw AIAnalysisError.stale}
            }
            #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
            let managed: IsolatedAuthoredEnrollment.AIContext?
            if IsolatedAuthoredEnrollment.hasMarker(realm, novel: novelID, chapter: receipt.chapter) {
                guard let chapter = receipt.phase == AIAnalysisMode.people.rawValue ? AIAnalysisMode.people : AIAnalysisMode(rawValue: receipt.phase) else { throw AIAnalysisError.stale }
                let current = try snapshot(realm: realm, novelID: novelID, chapter: receipt.chapter)
                managed = try IsolatedAuthoredEnrollment.aiContext(realm, snapshot: current,
                    rule: batchRule(realm: realm, novelID: novelID, allowUnconfigured: chapter == .people))
            } else { managed = nil }
            #endif
            for id in assignments {
                guard let a=FixedChapterDialogueAssignments.find(realm,novelID:novelID,chapter:receipt.chapter,id:id),
                      a.novelID==novelID,a.chapterNumber==receipt.chapter,a.contentHash==receipt.contentHash,
                      a.aiReviewState==pendingState,!a.isDeleted else{continue}
                #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
                if let managed {
                    let slot = AIReviewCloudBoundary.CurrentAssignment.Slot(page: managed.head.page, location: a.location, length: a.length)
                    guard let proposal = projectedOwners[id].flatMap(UUID.init(uuidString:)),
                          let state = try managed.store.getInsideWrite(slot, head: managed.head),
                          case .candidate(let storedProposal, let speaker, false) = state.value,
                          storedProposal == proposal,
                          try managed.store.rowIDInsideWrite(slot, head: managed.head) == id else { continue }
                    try managed.store.editInsideWrite(slot,
                        accept ? .confirm(proposal, state.stamp, speaker) : .reject(proposal, state.stamp),
                        writer: managed.writer, head: managed.head)
                    continue
                }
                #endif
                guard a.aiReviewOrigin==receipt.id || projectedOwners[id]==a.aiReviewOrigin else{continue}
                if !FixedChapterDialogueAssignments.legacyProjection(realm,novelID:novelID,chapter:receipt.chapter) {
                    var replacement=FixedChapterDialogueAssignments.entry(a)
                    replacement.reviewState=accept ? nil:rejectedState
                    try FixedChapterDialogueAssignments.replace(realm,row:a,with:replacement)
                } else {
                    a.aiReviewState=accept ? "":rejectedState
                }
            }
            receipt.disposition=accept ? "confirmed":rejectedState
            #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
            if managed != nil {
                if receipt.phase == AIAnalysisMode.people.rawValue {
                    let birthOrigin = receipt.id + ":" + receipt.runID
                    candidates.formUnion(affected.filter {
                        realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: $0)?.aiReviewOrigin == birthOrigin
                    })
                }
                continue
            }
            #endif
            candidates.formUnion(affected)
        }
        if accept {
            for id in candidates {
                guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),
                      person.novelID==novelID,person.aiReviewState==pendingState,!person.isDeleted else{continue}
                person.aiReviewState=""
            }
        } else {
            try pruneFinalRejectedPeople(realm:realm,novelID:novelID,eligible:candidates)
        }
    }

    /// A final phase disposition, not the reversible draft UI, is the only
    /// supported proof that an AI-only person may be physically removed.
    static func pruneFinalRejectedPeople(realm:Realm,novelID:String,eligible:Set<String>)throws {
        guard realm.isInWriteTransaction else{throw AIAnalysisError.stale}
        guard !eligible.isEmpty else{return}
        let receipts=realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID == %@",novelID)
        let current=Array(receipts).filter{currentReceipt(realm:realm,receipt:$0)}
        let live=Set(try current.filter{$0.disposition != rejectedState}.flatMap{try ids($0.personIDsJSON)})
        let references=Set(FixedChapterDialogueAssignments.rows(realm,novelID:novelID).filter{$0.kind=="person"}.map(\.personID))
        for id in eligible.subtracting(live).subtracting(references) {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),
                  person.novelID==novelID,!person.isDeleted,
                  [pendingState,rejectedState].contains(person.aiReviewState),!person.aiReviewOrigin.isEmpty else{continue}
            guard try current.contains(where:{ row in
                guard row.phase==AIAnalysisMode.people.rawValue,row.disposition==rejectedState,
                      person.aiReviewOrigin==row.id || person.aiReviewOrigin==row.id+":"+row.runID else{return false}
                return try ids(row.personIDsJSON).contains(id)
            }) else{continue}
            realm.delete(person)
        }
    }

    static func autoGuardID(novelID:String,chapter:Int,hash:String,range:NSRange)->String {AIAnalysisSnapshot.digest(novelID+"|\(chapter)|"+hash+"|\(range.location)|\(range.length)")}
    static func protectAutoRange(realm:Realm,novelID:String,chapter:Int,hash:String,range:NSRange){let row=RealmManualDialogueAutoGuard();row.id=autoGuardID(novelID:novelID,chapter:chapter,hash:hash,range:range);realm.add(row,update:.modified)}
    private static func autoRecord(realm:Realm,draft:AIBatchDraft,create:Bool=false)throws->RealmManualDialogueAutoRun {
        guard realm.isInWriteTransaction,let id=draft.autoRunID,UUID(uuidString:id) != nil else{throw AIAnalysisError.stale}
        if let row=realm.object(ofType:RealmManualDialogueAutoRun.self,forPrimaryKey:id){guard row.novelID==draft.novelID,row.first==draft.first,row.last==draft.last else{throw AIAnalysisError.stale};return row}
        guard create else{throw AIAnalysisError.stale}
        let row=RealmManualDialogueAutoRun();row.id=id;row.novelID=draft.novelID;row.first=draft.first;row.last=draft.last;realm.add(row);return row
    }
    static func beginAutoRun(realm:Realm,draft:AIBatchDraft)throws {let row=try autoRecord(realm:realm,draft:draft,create:true);guard !row.cancelled else{throw AIAnalysisError.stale}}
    // Page receipt and actual assignments share the same Realm transaction. JSON
    // checkpoints can safely be replayed after a process interruption.
    static func applyAutoPage(realm:Realm,draft:AIBatchDraft,page:AIBatchPage,excluded:Set<String>=[])throws->Int {
        let row=try autoRecord(realm:realm,draft:draft);guard !row.cancelled,draft.autoCancelled != true else{throw AIAnalysisError.stale}
        var pages=try JSONDecoder().decode([Int:[AutoAssignment]].self,from:Data(row.pagesJSON.utf8))
        if pages[page.chapter] != nil{return 0}
        guard page.dialogue != nil,try batchRule(realm:realm,novelID:draft.novelID)==draft.ruleIdentity else{throw AIAnalysisError.stale}
        let current=try snapshot(realm:realm,novelID:draft.novelID,chapter:page.chapter)
        guard current.hash==page.source.hash,current.quotes==page.source.quotes else{throw AIAnalysisError.stale}
        let priorPersonIDs=Set(pages.values.flatMap{$0}.map(\.personID))
        var recorded:[AutoAssignment]=[]
        for proposal in draft.effectiveQuotes(page) where draft.mayApply(proposal) && !excluded.contains(proposal.id) {
            guard let personID=proposal.personID,let quote=current.quotes.first(where:{$0.id==proposal.id}),!current.protects(quote.range),!page.source.protects(quote.range),realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:autoGuardID(novelID:draft.novelID,chapter:page.chapter,hash:current.hash,range:quote.range))==nil else{continue}
            if let existing=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID){guard !existing.isDeleted,existing.novelID==draft.novelID else{continue}}
            else {
                guard !priorPersonIDs.contains(personID),let candidate=draft.newPeople.first(where:{$0.id==personID}),AIPersonMatching.exact(candidate.name,in:current.people).isEmpty else{continue}
                let person=RealmManualDialoguePerson();person.id=candidate.id;person.novelID=draft.novelID;person.name=candidate.name
                if let voice=candidate.recommendedVoice,let origin=draft.pages.first(where:{$0.newPeople?.contains(where:{$0.id==candidate.id})==true}),let source=try? AIBatchDraft.source(origin.source,voiceCandidates:origin.extractionVoices ?? []){person.speakerID=(try? checkedVoice(voice,proposal:.init(id:candidate.id,name:candidate.name,evidence:candidate.evidence,selectedVoice:voice),snapshot:source,realm:realm)) ?? ""}
                if let style=candidate.avatarStyle {person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(style),as:UTF8.self)}
                realm.add(person)
            }
            let assignment=RealmManualDialogueAssignment();assignment.novelID=draft.novelID;assignment.chapterNumber=page.chapter;assignment.contentHash=current.hash;assignment.location=quote.range.location;assignment.length=quote.range.length;assignment.kind="person";assignment.personID=personID
            try FixedChapterDialogueAssignments.append(realm,[assignment]);recorded.append(.init(id:assignment.id,updated:assignment.updatedDate,personID:personID,chapter:page.chapter,hash:current.hash,location:quote.range.location,length:quote.range.length))
        }
        pages[page.chapter]=recorded;row.pagesJSON=String(decoding:try JSONEncoder().encode(pages),as:UTF8.self);return recorded.count
    }
    static func undoAutoRun(realm:Realm,draft:AIBatchDraft)throws->Int {
        let row=try autoRecord(realm:realm,draft:draft);return try undoAutoRecord(realm:realm,novelID:draft.novelID,runID:row.id)
    }
    static func undoAutoRecord(realm:Realm,novelID:String,runID:String)throws->Int {
        guard realm.isInWriteTransaction,let row=realm.object(ofType:RealmManualDialogueAutoRun.self,forPrimaryKey:runID),row.novelID==novelID else{throw AIAnalysisError.stale};row.cancelled=true
        let pages=try JSONDecoder().decode([Int:[AutoAssignment]].self,from:Data(row.pagesJSON.utf8));var removed=0
        for item in pages.values.flatMap({$0}) {
            guard let a=FixedChapterDialogueAssignments.find(realm,novelID:novelID,chapter:item.chapter,id:item.id),!a.isDeleted,a.novelID==novelID,a.updatedDate==item.updated,a.kind=="person",a.personID==item.personID,a.chapterNumber==item.chapter,a.contentHash==item.hash,a.location==item.location,a.length==item.length,realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:autoGuardID(novelID:novelID,chapter:item.chapter,hash:item.hash,range:NSRange(location:item.location,length:item.length)))==nil else{continue}
            if !FixedChapterDialogueAssignments.legacyProjection(realm,novelID:novelID,chapter:item.chapter) {
                try FixedChapterDialogueAssignments.replace(realm,row:a,with:nil)
            }
            else { RealmUtil.Delete(realm:realm,model:a) }
            removed+=1
        }
        return removed
    }
    static func autoStatus(realm:Realm,draft:AIBatchDraft)throws->(Int,Bool) {
        guard let id=draft.autoRunID,let row=realm.object(ofType:RealmManualDialogueAutoRun.self,forPrimaryKey:id) else{throw AIAnalysisError.stale}
        guard row.novelID==draft.novelID,row.first==draft.first,row.last==draft.last else{throw AIAnalysisError.stale}
        let pages=try JSONDecoder().decode([Int:[AutoAssignment]].self,from:Data(row.pagesJSON.utf8))
        guard pages.keys.sorted()==Array(draft.first..<(draft.first+pages.count)),pages.count<=draft.completedPages else{throw AIAnalysisError.stale}
        return (pages.count,row.cancelled)
    }
    static func autoHistory(realm:Realm,novelID:String)throws->[AutoRunSummary] {try realm.objects(RealmManualDialogueAutoRun.self).filter("novelID = %@",novelID).map{row in .init(id:row.id,first:row.first,last:row.last,applied:try JSONDecoder().decode([Int:[AutoAssignment]].self,from:Data(row.pagesJSON.utf8)).count,cancelled:row.cancelled)}}
    static func batchRule(realm:Realm,novelID:String,allowUnconfigured:Bool=false)throws->String {
        if let rule=DialogueRuleStore.configured(realm:realm,novelID:novelID){return rule.rawValue}
        if allowUnconfigured{return DialogueRuleStore.effective(realm:realm,novelID:novelID).rawValue}
        throw AIAnalysisError.stale
    }
    private static func reviewReceiptID(_ draft:AIBatchDraft)->String? {
        draft.reviewAdoptionID.map{"review-adoption:"+AIAnalysisSnapshot.digest(draft.novelID+"|"+$0+"|"+String(draft.first)+"|"+String(draft.completedPages))}
    }
    static func hasAdoptedCompletedPages(realm:Realm,draft:AIBatchDraft)->Bool {
        guard let id=reviewReceiptID(draft) else{return false}
        return realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:id) != nil
    }
    static func adoptCompletedPages(realm:Realm,draft:AIBatchDraft)throws->AIAnalysisApplySummary {
        guard realm.isInWriteTransaction,let id=reviewReceiptID(draft) else{throw AIAnalysisError.stale}
        if hasAdoptedCompletedPages(realm:realm,draft:draft){return .init(unchanged:draft.completedPages)}
        let result=try applyBatch(realm:realm,draft:draft.completedPrefix())
        // Separate key namespace from SHA-only automatic protected ranges; this
        // record type is device-local and excluded from CloudKit and backup.
        let receipt=RealmManualDialogueAutoGuard();receipt.id=id;realm.add(receipt)
        return result
    }
    static func applyBatch(realm:Realm,draft original:AIBatchDraft)throws->AIAnalysisApplySummary {
        guard realm.isInWriteTransaction,original.complete,original.autoRunID==nil else{throw AIAnalysisError.stale}
        let draft=try original.rebasedReview(rule:batchRule(realm:realm,novelID:original.novelID,allowUnconfigured:!original.phases.infersSpeakers)){try snapshot(realm:realm,novelID:original.novelID,chapter:$0)} ?? original
        try draft.validateCurrent(rule:batchRule(realm:realm,novelID:draft.novelID,allowUnconfigured:!draft.phases.infersSpeakers)){try snapshot(realm:realm,novelID:draft.novelID,chapter:$0)}
        var people:[RealmManualDialoguePerson]=[], assignments:[RealmManualDialogueAssignment]=[]
        var existingVoiceUpdates:[(RealmManualDialoguePerson,String)]=[]
        for detection in draft.existingDetections where draft.acceptedExistingVoices?.contains(detection.personID)==true {
            guard let voice=detection.recommendation,
                  let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:detection.personID),
                  !person.isDeleted,person.novelID==draft.novelID,
                  !hasValidSpeechSetting(person.speakerID,realm:realm),
                  let page=draft.pages.first(where:{$0.existingDetections?.contains(detection)==true}) else{continue}
            let snapshot=try AIBatchDraft.source(page.source,voiceCandidates:page.extractionVoices ?? [])
            let proposal=AIPersonProposal(id:detection.personID,name:detection.name,evidence:detection.evidence,selectedVoice:voice)
            existingVoiceUpdates.append((person,try checkedVoice(voice,proposal:proposal,snapshot:snapshot,realm:realm)))
        }
        var aliasUpdates:[(RealmManualDialoguePerson,String)]=[]
        for base in draft.basePeople {
            let aliases=draft.mergedAliases(base.id);guard !aliases.isEmpty else{continue}
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:base.id),!person.isDeleted else{throw AIAnalysisError.stale}
            let json=try CharacterAliases.encode(base.aliases+aliases,canonical:base.name)
            try CharacterAliases.checkAmbiguity(aliases,personID:base.id,novelID:draft.novelID,realm:realm)
            aliasUpdates.append((person,json))
        }
        for candidate in draft.newPeople where draft.isAccepted(candidate.id) {
            guard realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:candidate.id)==nil else{throw AIAnalysisError.stale}
            let person=RealmManualDialoguePerson();person.id=candidate.id;person.novelID=draft.novelID;person.name=draft.provisionalName(candidate)
            person.aliasesJSON=try CharacterAliases.encode(draft.provisionalAliases(candidate)+draft.mergedAliases(candidate.id),canonical:person.name)
            let voice:String
            if let manual=draft.personVoices?[candidate.id] {
                guard manual.isEmpty || hasValidSpeechSetting(manual,realm:realm) else{throw AIAnalysisError.stale};voice=manual
            } else if let recommendation=candidate.recommendedVoice {
                guard let page=draft.pages.first(where:{$0.newPeople?.contains(where:{$0.id==candidate.id})==true}) else{throw AIAnalysisError.invalidResult}
                let snapshot=try AIBatchDraft.source(page.source,voiceCandidates:page.extractionVoices ?? [])
                voice=try checkedVoice(recommendation,proposal:.init(id:candidate.id,name:candidate.name,evidence:candidate.evidence,selectedVoice:recommendation,voiceReason:candidate.voiceReason),snapshot:snapshot,realm:realm)
            }else{voice=""}
            person.speakerID=voice
            if let manual=draft.personAvatars?[candidate.id]{person.avatarStyleJSON=manual}
            else if let style=candidate.avatarStyle{person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(style),as:UTF8.self)}
            people.append(person)
        }
        for page in draft.pages where draft.phases.infersSpeakers {
            guard page.dialogue != nil else{throw AIAnalysisError.stale}
            for proposal in draft.effectiveQuotes(page) where draft.mayApply(proposal) {
                guard let person=proposal.personID,let quote=page.source.quotes.first(where:{$0.id==proposal.id}),!page.source.protects(quote.range) else{throw AIAnalysisError.protectedAssignment}
                let a=RealmManualDialogueAssignment();a.novelID=draft.novelID;a.chapterNumber=page.chapter;a.contentHash=page.source.hash;a.location=quote.range.location;a.length=quote.range.length;a.kind="person";a.personID=person;assignments.append(a)
            }
        }
        // All validation precedes mutation; the caller owns the single Realm transaction.
        for (person,aliases) in aliasUpdates{person.aliasesJSON=aliases;person.updatedDate=Date()}
        for (person,voice) in existingVoiceUpdates{person.speakerID=voice;person.updatedDate=Date()}
        for person in people{realm.add(person)}
        try FixedChapterDialogueAssignments.append(realm,assignments)
        return .init(newPeople:people.count,assignments:assignments.count,voices:existingVoiceUpdates.count)
    }
    static func snapshot(realm:Realm,novelID:String,chapter:Int,includeVoiceOnly:Bool=false,excludingPendingRunID:String?=nil)throws->AIAnalysisSnapshot {
        guard let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),!novel.isDeleted,
              let bulk=RealmStoryBulk.SearchStoryBulkWith(realm:realm,novelID:novelID,chapterNumber:chapter),
              let data=bulk.LoadCreamAssetBinary(),
              let stories=RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData:data),
              let story=stories.first(where:{$0.novelID==novelID && $0.chapterNumber==chapter}) else{throw AIAnalysisError.stale}
        // Sending and applying need the persisted body, not the shared reader's stale story/bulk caches.
        let content=story.content,hash=ManualDialogueDetector.hash(content)
        let runReceipts = excludingPendingRunID.map { run in
            realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@ AND runID = %@",novelID,run)
                .filter { currentReceipt(realm: realm, receipt: $0) }
        } ?? []
        let origins = Set(runReceipts.flatMap { [$0.id, $0.id + ":" + $0.runID] })
        let runAssignments = Set(runReceipts.flatMap { (try? ids($0.assignmentIDsJSON)) ?? [] })
        let people=try realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != %@",novelID,rejectedState).filter{$0.aiReviewState != pendingState || !origins.contains($0.aiReviewOrigin)}.map{AIAnalysisPerson(id:$0.id,name:$0.name,speakerID:$0.speakerID,aliases:try CharacterAliases.decode($0.aliasesJSON,canonical:$0.name))}
        let assignments=FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:chapter).filter{$0.contentHash==hash && ManualDialogueStore.includesAssignment($0, realm: realm) && ($0.aiReviewState != pendingState || (!origins.contains($0.aiReviewOrigin) && !runAssignments.contains($0.id)))}
        let ranges = ManualDialogueDetector.candidates(content, rule: DialogueRuleStore.effective(realm: realm, novelID: novelID)).map(\.range)
        let activeRanges = Set(ranges)
        let activeAssignments = assignments.filter { activeRanges.contains(NSRange(location:$0.location,length:$0.length)) }
        let protected=Set(activeAssignments.map{NSRange(location:$0.location,length:$0.length)})
        var existing:[NSRange:AIReviewSpeaker]=[:]
        let labels=RealmSpeakerSetting.selectionLabels(realm:realm)
        for a in activeAssignments.sorted(by: {$0.updatedDate < $1.updatedDate}) {
            let person=people.first{$0.id==a.personID}
            let speaker:AIReviewSpeaker
            if a.kind=="person" {speaker = .init(key:person.map{"person:"+$0.id},name:person?.name ?? NSLocalizedString("IrodoriL10n_No_character_review_required", value: "No character — review required", comment: "Irodori and AI interface"))}
            else if a.kind=="speaker" {speaker = .init(key:labels[a.speakerID] == nil ? nil : "speaker:"+a.speakerID,name:labels[a.speakerID] ?? NSLocalizedString("IrodoriL10n_No_speaker_review_required", value: "No speaker — review required", comment: "Irodori and AI interface"))}
            else {speaker = .init(key:nil,name:NSLocalizedString("IrodoriL10n_Default_dialogue_voice", value: "Default dialogue voice", comment: "Irodori and AI interface"))}
            existing[NSRange(location:a.location,length:a.length)]=speaker
        }
        let avatars=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != %@",novelID,rejectedState).sorted(byKeyPath:"id").compactMap{p -> ManualDialogueAvatarStyle? in
            let style=ManualDialogueAvatarStyle.decode(p.avatarStyleJSON) ?? ManualDialogueAvatar.initial(personID:p.id)
            return style.userImageID==nil ? style:nil
        }
        var generation: UUID?
        #if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
        if IsolatedAuthoredEnrollment.hasMarker(realm, novel: novelID, chapter: chapter) {
            let page = AIReviewCloudBoundary.PageProof(novelID: novelID, chapter: chapter, contentHash: hash,
                ruleIdentity: DialogueRuleStore.effective(realm: realm, novelID: novelID).rawValue)
            try IsolatedAuthoredEnrollment.requireActive(realm, page: page)
            generation = try IsolatedBodyRetirement.enrolledCurrentHead(realm: realm, page: page).token
        }
        #endif
        return try .init(novelID:novelID,chapter:chapter,content:content,people:Array(people),ranges:ranges,protectedRanges:protected,existingSpeakers:existing,voiceCandidates:SpeakerAICandidate.available(realm:realm),localAvatarStyles:Array(avatars),voiceOnlyPersonIDs:includeVoiceOnly ? voiceOnlyPersonIDs(in:Array(people),realm:realm):nil,authoredGeneration:generation)
    }
    static func validate(realm:Realm,snapshot old:AIAnalysisSnapshot,allowAddedPeople:Bool=false)throws {
        let current=try snapshot(realm:realm,novelID:old.novelID,chapter:old.chapter)
        if allowAddedPeople {_ = try old.includingAddedPeople(from:current)}
        else {guard current.hash==old.hash,current.people==old.people,current.quotes==old.quotes else{throw AIAnalysisError.stale}}
    }
    // Called inside the editor's existing write transaction and playback-configuration invalidation path.
    static func hasValidSpeechSetting(_ id:String,realm:Realm)->Bool {
        guard !id.isEmpty,let setting=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id) else{return false};return !setting.isDeleted
    }
    static func voiceOnlyPersonIDs(in people:[AIAnalysisPerson],realm:Realm)->Set<String> {
        Set(people.filter{!hasValidSpeechSetting($0.speakerID,realm:realm)}.map(\.id))
    }
    static func checkedVoice(_ voice:SpeakerAICandidate,proposal:AIPersonProposal,snapshot:AIAnalysisSnapshot,realm:Realm)throws->String {
        guard let setting=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:voice.speakerID),!setting.isDeleted,
              SpeakerAICandidate(setting).id==voice.id,SpeakerAICandidate(setting).revision==voice.revision,
              SpeakerAIProfile.unavailableReason(setting,realm:realm)==nil,
              proposal.voiceManuallySelected==true || (setting.aiVoiceCandidate && snapshot.voiceCandidates.contains(where:{$0.id==voice.id && $0.revision==voice.revision})) else{throw AIAnalysisError.stale}
        return setting.name
    }
    static func applyPeople(realm:Realm,snapshot:AIAnalysisSnapshot,proposals:[AIPersonProposal],selected:Set<String>,mergeTargets:[String:String],plan:AIPeopleApplyPlan?=nil)throws->AIAnalysisApplySummary {
        guard realm.isInWriteTransaction else{throw AIConnectionError.storage_failed}
        if let plan {
            guard try peoplePlan(snapshot:snapshot,proposals:proposals,selected:selected,mergeTargets:mergeTargets,newIDs:plan.newIDs)==plan else{throw AIAnalysisError.invalidResult}
            let current=try self.snapshot(realm:realm,novelID:snapshot.novelID,chapter:snapshot.chapter)
            if current.hash==snapshot.hash,current.quotes==snapshot.quotes,current.people==plan.expectedPeople {
                return .init(unchanged:selected.count)
            }
            // Before a first application, the original dictionary must still match exactly.
            guard current.hash==snapshot.hash,current.people==snapshot.people,current.quotes==snapshot.quotes else{throw AIAnalysisError.stale}
        }
        try validate(realm:realm,snapshot:snapshot)
        guard Set(proposals.map(\.id)).count==proposals.count else{throw AIAnalysisError.invalidResult}
        let byID=Dictionary(uniqueKeysWithValues:proposals.map{($0.id,$0)})
        guard selected.isSubset(of:Set(byID.keys)) else{throw AIAnalysisError.invalidResult}
        let people=Dictionary(uniqueKeysWithValues:snapshot.people.map{($0.id,$0)})
        var additions:[RealmManualDialoguePerson]=[], updates:[String:[String]]=[:], voiceUpdates:[String:String]=[:], summary=AIAnalysisApplySummary()
        for id in selected.sorted() {
            let proposal=byID[id]!, name=try CharacterAliases.name(proposal.name)
            guard proposal.evidence.contains(name),snapshot.content.contains(proposal.evidence) else{throw AIAnalysisError.invalidResult}
            if let action=mergeTargets[id],action.hasPrefix("voice:") {
                let target=String(action.dropFirst(6))
                guard let person=people[target],!hasValidSpeechSetting(person.speakerID,realm:realm),let voice=proposal.selectedVoice,
                      AIPersonMatching.exact(name,in:snapshot.people).contains(where:{$0.id==target}) else{throw AIAnalysisError.stale}
                let chosen=try checkedVoice(voice,proposal:proposal,snapshot:snapshot,realm:realm)
                if let previous=voiceUpdates[target],previous != chosen{throw AIAnalysisError.invalidResult}
                if voiceUpdates[target]==nil{summary.voices+=1};voiceUpdates[target]=chosen;continue
            }
            let exact=AIPersonMatching.exact(name,in:snapshot.people)
            if exact.count==1 {
                if let target=mergeTargets[id],!target.isEmpty,target != "new",target != exact[0].id{throw CharacterAliasError.ambiguous(name)}
                summary.unchanged+=1;continue
            }
            if let target=mergeTargets[id],!target.isEmpty {
                guard let person=people[target] else{throw AIAnalysisError.stale}
                var aliases=updates[target] ?? person.aliases
                if name==person.name || aliases.contains(name) {summary.unchanged+=1;continue}
                try CharacterAliases.checkAmbiguity([name],personID:target,novelID:snapshot.novelID,realm:realm)
                // Include other selected additions/aliases in the same atomic preview application.
                if additions.contains(where:{$0.name==name}) || updates.contains(where:{$0.key != target && $0.value.contains(name)}) {throw CharacterAliasError.ambiguous(name)}
                aliases.append(name);updates[target]=try CharacterAliases.normalized(aliases,canonical:person.name);summary.aliases+=1
            } else {
                if updates.values.contains(where:{$0.contains(name)}) {throw CharacterAliasError.ambiguous(name)}
                let person=RealmManualDialoguePerson();if let id=plan?.newIDs[id]{person.id=id};person.novelID=snapshot.novelID;person.name=name
                if let voice=proposal.selectedVoice {
                    person.speakerID=try checkedVoice(voice,proposal:proposal,snapshot:snapshot,realm:realm)
                }
                let used=(snapshot.localAvatarStyles ?? [])+additions.compactMap{ManualDialogueAvatarStyle.decode($0.avatarStyleJSON)}
                let style=proposal.avatarStyle ?? ManualDialogueAvatar.recommendedStyle(artwork:proposal.recommendedArtwork,voice:proposal.selectedVoice,identity:snapshot.novelID+"|"+proposal.name,occupied:used)
                guard style.userImageID==nil,ManualDialogueAvatar.isSelectable(style.artwork) else{throw AIAnalysisError.invalidResult}
                person.avatarStyleJSON=String(decoding:try JSONEncoder().encode(style),as:UTF8.self)
                additions.append(person);summary.newPeople+=1
            }
        }
        // Complete validation before changing anything, including in callers that catch inside a transaction.
        let encoded=try Dictionary(uniqueKeysWithValues:updates.map{(id,values) in (id,try CharacterAliases.encode(values,canonical:people[id]!.name))})
        for (id,json) in encoded {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),!person.isDeleted else{throw AIAnalysisError.stale}
            person.aliasesJSON=json;person.updatedDate=Date()
        }
        for (id,voice) in voiceUpdates {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),!person.isDeleted else{throw AIAnalysisError.stale}
            person.speakerID=voice;person.updatedDate=Date()
        }
        for person in additions{realm.add(person)}
        return summary
    }
    static func peoplePlan(snapshot:AIAnalysisSnapshot,proposals:[AIPersonProposal],selected:Set<String>,mergeTargets:[String:String],newIDs:[String:String]?=nil)throws->AIPeopleApplyPlan {
        guard Set(proposals.map(\.id)).count==proposals.count,selected.isSubset(of:Set(proposals.map(\.id))) else{throw AIAnalysisError.invalidResult}
        var values=Dictionary(uniqueKeysWithValues:snapshot.people.map{($0.id,$0)}),ids:[String:String]=[:]
        let byID=Dictionary(uniqueKeysWithValues:proposals.map{($0.id,$0)})
        for proposalID in selected.sorted() {
            let proposal=byID[proposalID]!,name=try CharacterAliases.name(proposal.name)
            guard snapshot.content.contains(proposal.evidence),proposal.evidence.contains(name) else{throw AIAnalysisError.invalidResult}
            if let action=mergeTargets[proposal.id],action.hasPrefix("voice:") {
                let target=String(action.dropFirst(6))
                guard var person=values[target],let voice=proposal.selectedVoice,AIPersonMatching.exact(name,in:snapshot.people).contains(where:{$0.id==target}) else{throw AIAnalysisError.invalidResult}
                if let prior=selected.filter({$0 != proposal.id}).compactMap({byID[$0]}).first(where:{mergeTargets[$0.id]==action && $0.selectedVoice?.speakerID != voice.speakerID}){_ = prior;throw AIAnalysisError.invalidResult}
                person = .init(id:person.id,name:person.name,speakerID:voice.speakerID,aliases:person.aliases);values[target]=person;continue
            }
            let exact=AIPersonMatching.exact(name,in:snapshot.people)
            if exact.count==1 {
                if let target=mergeTargets[proposal.id],!target.isEmpty,target != "new",target != exact[0].id{throw CharacterAliasError.ambiguous(name)}
                continue
            }
            if let target=mergeTargets[proposal.id],!target.isEmpty,target != "new" {
                guard var person=values[target] else{throw AIAnalysisError.stale}
                if name != person.name && !person.aliases.contains(name) {
                    guard !values.values.contains(where:{$0.id != target && ($0.name==name || $0.aliases.contains(name))}) else{throw CharacterAliasError.ambiguous(name)}
                    person.aliases=try CharacterAliases.normalized(person.aliases+[name],canonical:person.name);values[target]=person
                }
            } else {
                let id=newIDs?[proposal.id] ?? UUID().uuidString;guard UUID(uuidString:id) != nil,values[id]==nil else{throw AIAnalysisError.invalidResult};ids[proposal.id]=id;values[id] = .init(id:id,name:name,speakerID:proposal.selectedVoice?.speakerID ?? "")
            }
        }
        if let newIDs {guard newIDs==ids else{throw AIAnalysisError.invalidResult}}
        return .init(newIDs:ids,expectedPeople:values.values.sorted{$0.id<$1.id})
    }
    static func applyQuotes(realm:Realm,snapshot:AIAnalysisSnapshot,proposals:[AIQuoteProposal],selected:Set<String>,assignmentIDs:[String:String]=[:])throws->Int {
        guard realm.isInWriteTransaction else{throw AIConnectionError.storage_failed}
        // A persisted plan supplies stable assignment IDs. A committed transaction can be
        // recognized after process termination even if its JSON cleanup did not run.
        if !assignmentIDs.isEmpty {
            guard Set(assignmentIDs.keys)==selected,Set(assignmentIDs.values).count==selected.count else{throw AIAnalysisError.invalidResult}
            let present=assignmentIDs.values.compactMap{FixedChapterDialogueAssignments.find(realm,novelID:snapshot.novelID,chapter:snapshot.chapter,id:$0)}
            if !present.isEmpty {
                guard present.count==selected.count else{throw AIAnalysisError.stale}
                for proposal in proposals where selected.contains(proposal.id) {
                    guard let quote=snapshot.quotes.first(where:{$0.id==proposal.id}),let a=FixedChapterDialogueAssignments.find(realm,novelID:snapshot.novelID,chapter:snapshot.chapter,id:assignmentIDs[proposal.id]!),!a.isDeleted,a.novelID==snapshot.novelID,a.chapterNumber==snapshot.chapter,a.contentHash==snapshot.hash,a.location==quote.range.location,a.length==quote.range.length,a.kind=="person",a.personID==proposal.personID else{throw AIAnalysisError.stale}
                }
                return present.count
            }
        }
        try validate(realm:realm,snapshot:snapshot,allowAddedPeople:true)
        guard Set(proposals.map(\.id)).count==proposals.count,Set(proposals.map(\.id))==Set(snapshot.quotes.map(\.id)),selected.isSubset(of:Set(proposals.map(\.id))) else{throw AIAnalysisError.invalidResult}
        let people=Set(snapshot.people.map(\.id)),byQuote=Dictionary(uniqueKeysWithValues:snapshot.quotes.map{($0.id,$0)})
        let current=try self.snapshot(realm:realm,novelID:snapshot.novelID,chapter:snapshot.chapter)
        var additions:[RealmManualDialogueAssignment]=[]
        for proposal in proposals where selected.contains(proposal.id) {
            guard let person=proposal.personID,people.contains(person),let quote=byQuote[proposal.id] else{throw AIAnalysisError.invalidResult}
            guard !snapshot.protects(quote.range),!current.protects(quote.range) else{throw AIAnalysisError.protectedAssignment}
            let a=RealmManualDialogueAssignment();if let id=assignmentIDs[proposal.id]{a.id=id};a.novelID=snapshot.novelID;a.chapterNumber=snapshot.chapter;a.contentHash=snapshot.hash
            a.location=quote.range.location;a.length=quote.range.length;a.kind="person";a.personID=person
            additions.append(a)
        }
        try FixedChapterDialogueAssignments.append(realm,additions)
        return additions.count
    }
}

// Confirmation snapshots are local values; no retained Realm objects or credentials.
enum ManualPersonMaintenance {
    struct PersonState:Equatable {
        let id:String,name:String,aliases:String,speakerID:String,updated:Date
        init(_ p:RealmManualDialoguePerson){id=p.id;name=p.name;aliases=p.aliasesJSON;speakerID=p.speakerID;updated=p.updatedDate}
    }
    struct AssignmentState:Equatable {
        let id:String,chapter:Int,hash:String,location:Int,length:Int,kind:String,person:String,speaker:String,updated:Date
        init(_ a:RealmManualDialogueAssignment){id=a.id;chapter=a.chapterNumber;hash=a.contentHash;location=a.location;length=a.length;kind=a.kind;person=a.personID;speaker=a.speakerID;updated=a.updatedDate}
    }
    struct Preview:Equatable {
        let novelID:String,source:PersonState,target:PersonState?,assignments:[AssignmentState],voiceChoices:[String]
    }
    static func preview(realm:Realm,novelID:String,sourceID:String,targetID:String?=nil)throws->Preview {
        guard let source=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:sourceID),!source.isDeleted,source.novelID==novelID else{throw AIAnalysisError.stale}
        var target:RealmManualDialoguePerson?
        if let id=targetID {
            guard id != sourceID,let value=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),!value.isDeleted,value.novelID==novelID else{throw AIAnalysisError.stale};target=value
        }
        var currentHashes=[Int:String]()
        var missing=Set<Int>()
        let references=FixedChapterDialogueAssignments.rows(realm,novelID:novelID,includeRejected:true)
            .filter{ row in
                guard row.kind=="person" && row.personID==sourceID else{return false}
                guard row.realm != nil,!FixedChapterDialogueAssignments.legacyProjection(realm,novelID:novelID,chapter:row.chapterNumber)
                else{return true}
                let chapter=row.chapterNumber
                if let hash=currentHashes[chapter]{return hash==row.contentHash}
                if missing.contains(chapter){return false}
                guard let body=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter)
                else{missing.insert(chapter);return false}
                let hash=ManualDialogueDetector.hash(body.content);currentHashes[chapter]=hash
                return hash==row.contentHash
            }.sorted{$0.id<$1.id}.map(AssignmentState.init)
        var choices:[String]=[]
        if let target {
            choices=[target.speakerID,source.speakerID].filter{AIAnalysisRealmStore.hasValidSpeechSetting($0,realm:realm)}.reduce(into:[]){if !$0.contains($1){$0.append($1)}}
            if choices.isEmpty{choices=[target.speakerID]}
        }
        return .init(novelID:novelID,source:PersonState(source),target:target.map(PersonState.init),assignments:Array(references),voiceChoices:choices)
    }
    static func mergedAliases(realm:Realm,source:RealmManualDialoguePerson,target:RealmManualDialoguePerson,
                              checkCanonical:Bool=false)throws->String {
        let from=try CharacterAliases.decode(source.aliasesJSON,canonical:source.name)
        let to=try CharacterAliases.decode(target.aliasesJSON,canonical:target.name)
        let aliases=try CharacterAliases.normalized(to+[source.name]+from,canonical:target.name)
        let checked=checkCanonical ? aliases+[target.name] : aliases
        for other in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@",target.novelID) where other.id != source.id && other.id != target.id {
            let names=Set([other.name]+(try CharacterAliases.decode(other.aliasesJSON,canonical:other.name)))
            if checked.contains(where:names.contains){throw CharacterAliasError.ambiguous(other.name)}
        }
        return try CharacterAliases.encode(aliases,canonical:target.name)
    }
    static func apply(realm:Realm,expected:Preview,speakerID:String?=nil)throws {
        #if DEBUG && targetEnvironment(simulator)
        guard !IsolatedCurrentPersonMerge.isSelected(realm,novel:expected.novelID) else{throw AIAnalysisError.stale}
        #endif
        guard realm.isInWriteTransaction,try preview(realm:realm,novelID:expected.novelID,sourceID:expected.source.id,targetID:expected.target?.id)==expected,
              let source=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:expected.source.id) else{throw AIAnalysisError.stale}
        var mergedAliases:String?
        if let targetState=expected.target {
            guard let speakerID,expected.voiceChoices.contains(speakerID) else{throw AIAnalysisError.invalidResult}
            guard let target=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:targetState.id) else{throw AIAnalysisError.stale}
            mergedAliases=try Self.mergedAliases(realm:realm,source:source,target:target)
        }
        // All checks above precede mutation, including callers catching inside a transaction.
        for state in expected.assignments {
            guard let assignment=FixedChapterDialogueAssignments.find(realm,novelID:expected.novelID,chapter:state.chapter,id:state.id) else{throw AIAnalysisError.stale}
            if !FixedChapterDialogueAssignments.legacyProjection(realm,novelID:expected.novelID,chapter:state.chapter) {
                let old=FixedChapterDialogueAssignments.entry(assignment)
                let next=expected.target.map{FixedChapterDialogueAssignments.Entry(location:old.location,length:old.length,kind:old.kind,
                    personID:$0.id,speakerID:old.speakerID,writeID:old.writeID,updated:Date(),reviewState:old.reviewState,reviewOrigin:old.reviewOrigin)}
                try FixedChapterDialogueAssignments.replace(realm,row:assignment,with:next)
            } else if let target=expected.target {assignment.personID=target.id;assignment.updatedDate=Date()}
            else {RealmUtil.Delete(realm:realm,model:assignment)}
        }
        if let targetState=expected.target,let target=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:targetState.id) {
            target.aliasesJSON=mergedAliases!;target.speakerID=speakerID!;target.updatedDate=Date()
        }
        RealmUtil.Delete(realm:realm,model:source)
    }
    static func previewDeletes(realm:Realm,novelID:String,sourceIDs:Set<String>)throws->[Preview] {
        guard !sourceIDs.isEmpty else { throw AIAnalysisError.invalidResult }
        return try sourceIDs.sorted().map { try preview(realm:realm,novelID:novelID,sourceID:$0) }
    }
    // Validate all selections before modifying any references. The caller
    // propagates errors out of the enclosing Realm write for rollback.
    static func applyDeletes(realm:Realm,expected:[Preview])throws {
        guard realm.isInWriteTransaction,let first=expected.first,
              expected.allSatisfy({$0.novelID==first.novelID && $0.target==nil}),
              Set(expected.map(\.source.id)).count==expected.count else {throw AIAnalysisError.stale}
        let fresh=try previewDeletes(realm:realm,novelID:first.novelID,sourceIDs:Set(expected.map(\.source.id)))
        guard fresh==expected.sorted(by:{$0.source.id<$1.source.id}) else{throw AIAnalysisError.stale}
        for item in fresh {try apply(realm:realm,expected:item)}
    }
}


#if DEBUG && targetEnvironment(simulator)
/// Explicit synthetic cast ownership. A redirect retains one terminal
/// decision and no canonical person values. Slots keep their original raw
/// speaker identity/fingerprint; display and playback resolve it separately.
enum IsolatedCurrentPersonMerge {
    typealias Head = AIAnalysisRealmStore.IsolatedBodyRetirement.Head
    enum Failure: Error, Equatable {case scope, stale, collision, cycle}
    struct Epoch: Codable, Equatable {
        let revision: UInt64
        let nonce: UUID
    }
    struct Plan: Codable, Equatable {
        let version: Int
        let head: Head
        let source, target: UUID
        let before, after: Epoch
        let sourceDigest, targetDigest: String
        let voice: String
        let modification: Date
    }
    private struct Cast: Codable {
        let version: Int
        let novel: String
        let head: Head
        let epoch: Epoch
        // Latest simulated authority receipt only; omitted on replicas and every ordinary path.
        var offlineAuthorityChoice: Plan? = nil
    }
    private struct Redirect: Codable {
        let version: Int
        let novel: String
        let source, target: UUID
        let at: Epoch
    }
    private struct Endpoint: Codable, Equatable {
        let id: String
        let novel: String
        let name, aliases, voice, avatar, origin, review: String
        let revision: UInt64
        let deleted: Bool
        init(_ p:RealmManualDialoguePerson){
            id=p.id;novel=p.novelID;name=p.name;aliases=p.aliasesJSON;voice=p.speakerID;avatar=p.avatarStyleJSON
            origin=p.aiReviewOrigin;review=p.aiReviewState;deleted=p.isDeleted
            revision=p.updatedDate.timeIntervalSinceReferenceDate.bitPattern
        }
    }
    private static func encode<T:Encodable>(_ value:T)throws->Data {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        return try encoder.encode(value)
    }
    private static func hasSchema(_ realm:Realm)->Bool {
        realm.configuration.inMemoryIdentifier==nil && IsolatedCurrentStateFixture.permits(realm) &&
            realm.schema.objectSchema.contains{$0.className==AIReviewBodyAuthorityRecord.className()}
    }
    private static func castKey(_ novel:String)->String {"cast-merge-v1:"+AIAnalysisSnapshot.digest(novel)}
    private static func redirectKey(_ novel:String,_ id:UUID)->String {castKey(novel)+":redirect:"+id.uuidString}
    static func isSelected(_ realm:Realm, novel:String)->Bool {
        hasSchema(realm) && novel.hasPrefix("synthetic-") &&
            realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:castKey(novel)) != nil
    }
    private static func cast(_ realm:Realm,novel:String)throws->Cast {
        guard isSelected(realm,novel:novel),
              let row=realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:castKey(novel)), row.payload.count<=8192
        else{throw Failure.scope}
        let value=try JSONDecoder().decode(Cast.self,from:row.payload)
        guard value.version==1,value.novel==novel,value.head.page.novelID==novel,
              AIAnalysisRealmStore.IsolatedAuthoredEnrollment.visibilityIsAuthorized(realm,novel:novel,chapter:value.head.page.chapter)
        else{throw Failure.scope}
        return value
    }
    private static func verifyActive(_ realm:Realm,head:Head)throws {
        let page=head.page
        let snapshot=try AIAnalysisRealmStore.snapshot(realm:realm,novelID:page.novelID,chapter:page.chapter)
        guard try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.aiContext(realm,snapshot:snapshot,rule:page.ruleIdentity)?.head==head
        else{throw Failure.stale}
    }
    private static func put(_ realm:Realm,id:String,payload:Data) {
        let row=AIReviewBodyAuthorityRecord();row.id=id;row.payload=payload;realm.add(row,update:.modified)
    }
    static func enroll(_ realm:Realm,head:Head, epoch:Epoch) throws {
        guard hasSchema(realm),head.page.novelID.hasPrefix("synthetic-"),epoch.revision==1,
              !isSelected(realm,novel:head.page.novelID),!realm.isInWriteTransaction else{throw Failure.scope}
        try realm.write {
            try verifyActive(realm,head:head)
            guard !isSelected(realm,novel:head.page.novelID) else{throw Failure.stale}
            try put(realm,id:castKey(head.page.novelID),payload:encode(Cast(version:1,novel:head.page.novelID,head:head,epoch:epoch)))
        }
    }

    static func prepare(_ realm:Realm, selection:ManualPersonMaintenance.Preview, voice:String) throws -> Plan {
        guard !realm.isInWriteTransaction,
              let source=UUID(uuidString:selection.source.id),
              let targetState=selection.target,let target=UUID(uuidString:targetState.id),
              selection.voiceChoices.contains(voice),
              try ManualPersonMaintenance.preview(realm:realm,novelID:selection.novelID,sourceID:source.uuidString,targetID:target.uuidString)==selection
        else{throw Failure.stale}
        let state=try cast(realm,novel:selection.novelID)
        try verifyActive(realm,head:state.head)
        let (s,t)=try endpoints(realm,novel:state.novel,source:source,target:target)
        _=try ManualPersonMaintenance.mergedAliases(realm:realm,source:s,target:t,checkCanonical:true)
        guard state.epoch.revision<UInt64.max else{throw Failure.stale}
        return .init(version:1,head:state.head,source:source,target:target,before:state.epoch,
            after:.init(revision:state.epoch.revision+1,nonce:UUID()),sourceDigest:try digest(s),
            targetDigest:try digest(t),voice:voice,modification:Date(timeIntervalSinceReferenceDate:floor(Date().timeIntervalSinceReferenceDate)))
    }
    private static func digest(_ row:RealmManualDialoguePerson)throws->String {
        let bytes=try encode(Endpoint(row))
        guard bytes.count<=64*1024 else{throw Failure.scope}
        return AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver.digest(bytes)
    }
    private static func endpoints(_ realm:Realm,novel:String,source:UUID,target:UUID)throws->(RealmManualDialoguePerson,RealmManualDialoguePerson){
        guard source != target,
              let s=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:source.uuidString),
              let t=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:target.uuidString),
              s.novelID==novel,t.novelID==novel,!s.isDeleted,!t.isDeleted,s.aiReviewState.isEmpty,t.aiReviewState.isEmpty,
              realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:redirectKey(novel,source))==nil,
              realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:redirectKey(novel,target))==nil
        else{throw Failure.stale}
        // This first scope supports direct redirects only. Do not admit
        // a chain-forming merge that could invalidate an older visible slot.
        let incoming=realm.objects(AIReviewBodyAuthorityRecord.self).filter("id BEGINSWITH %@",castKey(novel)+":redirect:")
        guard incoming.count<=256 else{throw Failure.scope}
        for row in incoming {
            guard row.payload.count<=1024,
                  let redirect=try? JSONDecoder().decode(Redirect.self,from:row.payload),redirect.version==1,
                  redirect.novel==novel,redirect.source != redirect.target,row.id==redirectKey(novel,redirect.source)
            else{throw Failure.collision}
            guard redirect.target != source else{throw Failure.cycle}
        }
        return (s,t)
    }

    /// Only the selected scratch authorizer issues a result after its exact
    /// durable epoch CAS. Independent receivers cannot apply a bare local plan.
    struct Admission {
        fileprivate let plan:Plan
        fileprivate let endpointProof: (source:String,target:String)?
        fileprivate init(_ plan:Plan, endpointProof:(String,String)?=nil){self.plan=plan;self.endpointProof=endpointProof}
    }
    final class Authorizer {
        private let authority:Realm
        init(realm:Realm) {authority=realm}
        func select(_ plan:Plan)throws->Admission {
            try IsolatedCurrentPersonMerge.project(authority,plan:plan,keepOfflineChoice:true)
            return Admission(plan)
        }
        func readLatest(novel:String)throws->Admission {
            let current=try cast(authority,novel:novel)
            guard let plan=current.offlineAuthorityChoice,plan.head==current.head,plan.after==current.epoch,
                  try effectiveID(authority,novel:novel,id:plan.source.uuidString)==plan.target.uuidString
            else{throw Failure.stale}
            try verifyActive(authority,head:current.head)
            return Admission(plan)
        }
    }
    static func apply(_ realm:Realm, admission:Admission) throws {
        try project(realm,plan:admission.plan,proof:admission.endpointProof)
    }
    private static func project(_ realm:Realm,plan:Plan,proof:(source:String,target:String)?=nil,keepOfflineChoice:Bool=false)throws {
        guard !realm.isInWriteTransaction else{throw Failure.scope}
        try realm.write {
            let novel=plan.head.page.novelID
            let state=try cast(realm,novel:novel)
            if state.epoch==plan.after, state.head==plan.head,
               let row=realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:redirectKey(novel,plan.source)),
               row.payload.count<=1024,
               let existing=try? JSONDecoder().decode(Redirect.self,from:row.payload),
               existing.version==1,existing.novel==novel,existing.source==plan.source,
               existing.target==plan.target,existing.at==plan.after,
               (try? effectiveID(realm,novel:novel,id:plan.source.uuidString)) != nil {
                return  // exact latest merge retry; do not restore its old selected fields
            }
            guard plan.version==1,state.head==plan.head,state.epoch==plan.before,
                  plan.before.revision<UInt64.max,plan.after.revision==plan.before.revision+1,
                  plan.after.nonce != plan.before.nonce,plan.modification.timeIntervalSinceReferenceDate.isFinite
            else{throw Failure.stale}
            try verifyActive(realm,head:plan.head)
            let (s,t)=try endpoints(realm,novel:novel,source:plan.source,target:plan.target)
            guard try digest(s)==plan.sourceDigest,try digest(t)==plan.targetDigest else{throw Failure.stale}
            let choices=try ManualPersonMaintenance.preview(realm:realm,novelID:novel,sourceID:s.id,targetID:t.id).voiceChoices
            guard choices.contains(plan.voice),plan.voice.isEmpty || AIAnalysisRealmStore.hasValidSpeechSetting(plan.voice,realm:realm)
            else{throw Failure.collision}
            let aliases=try ManualPersonMaintenance.mergedAliases(realm:realm,source:s,target:t,checkCanonical:true)
            let final=try encode(Cast(version:1,novel:novel,head:plan.head,epoch:plan.after,offlineAuthorityChoice:keepOfflineChoice ? plan:nil))
            let redir=try encode(Redirect(version:1,novel:novel,source:plan.source,target:plan.target,at:plan.after))
            // No assignments or receipts are rewritten. A raw old UUID stays
            // available for slot ownership proof; it evaluates to the target.
            t.aliasesJSON=aliases;t.speakerID=plan.voice;t.updatedDate=plan.modification
            s.isDeleted=true;s.updatedDate=plan.modification
            if let proof {guard try digest(s)==proof.source,try digest(t)==proof.target else{throw Failure.collision}}
            put(realm,id:redirectKey(novel,plan.source),payload:redir)
            put(realm,id:castKey(novel),payload:final)
        }
    }

    static func effectiveID(_ realm:Realm,novel:String,id:String)throws->String {
        guard isSelected(realm,novel:novel) else{return id}
        let book=try cast(realm,novel:novel)
        guard var cursor=UUID(uuidString:id),cursor.uuidString==id else{throw Failure.scope}
        var seen=Set<UUID>(),previous:UInt64=0
        for _ in 0..<9 {
            guard seen.insert(cursor).inserted else{throw Failure.cycle}
            guard let p=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:cursor.uuidString),p.novelID==novel
            else{throw Failure.stale}
            guard let row=realm.object(ofType:AIReviewBodyAuthorityRecord.self,forPrimaryKey:redirectKey(novel,cursor)) else {
                guard !p.isDeleted,p.aiReviewState != AIAnalysisRealmStore.rejectedState else{throw Failure.stale}
                return cursor.uuidString
            }
            guard row.payload.count<=1024,p.isDeleted else{throw Failure.collision}
            let r=try JSONDecoder().decode(Redirect.self,from:row.payload)
            guard r.version==1,r.novel==novel,r.source==cursor,r.target != cursor,
                  r.at.revision>previous,r.at.revision<=book.epoch.revision,
                  r.at.revision != book.epoch.revision || r.at.nonce==book.epoch.nonce else{throw Failure.cycle}
            previous=r.at.revision;cursor=r.target
        }
        throw Failure.cycle
    }
}
#endif


#if DEBUG && targetEnvironment(simulator)
extension IsolatedCurrentPersonMerge {
    /// Remote authority candidate for one exact synthetic two-person cast.
    /// The pair has a single terminal manifest; the ordinary Person rows
    /// supply both exact current endpoint values. No separate history table.
    @MainActor final class RemoteAuthority {
        typealias Wire = AIReviewCloudBoundary.IsolatedCurrentAssignmentWire
        struct Row: Codable, Equatable {
            let format: Int
            let head: Head
            let epoch: Epoch
        }
        private struct Terminal: Codable, Equatable {
            let format: Int
            let head: Head
            let source, target: UUID
            let before, after: Epoch
            let sourceBefore, targetBefore, sourceAfter, targetAfter: String
        }
        private struct EndpointRecord: Codable, Equatable {
            struct Fence: Codable, Equatable { let target:UUID;let epoch:Epoch }
            let format:Int
            let value:Endpoint
            let terminal:Fence?
        }
        struct Operations {
            let account: () async throws -> String
            let atomic: (CKRecordZone.ID) async throws -> Bool
            let fetch: (CKRecord.ID) async throws -> CKRecord
            let save: Wire.Save
        }
        let head: Head
        let allowed: Set<CKRecord.ID>
        let headID, terminalID: CKRecord.ID
        let endpointIDs: [UUID:CKRecord.ID]
        private let pin:AIReviewCloudBoundary.IsolatedIncarnationPin
        private let ops:Operations
        private let lease:()->Bool
        private let wire:Wire
        private let first, second: UUID
        private var busy=false

        init(pin:AIReviewCloudBoundary.IsolatedIncarnationPin,run:UUID,head:Head,
             endpoints:(UUID,UUID),entitlements:[String:Any],lease:@escaping()->Bool,operations:Operations) throws {
            guard pin.incarnation==run,head.version==1,head.page.valid,head.page.novelID=="synthetic-cast-"+run.uuidString,
                  endpoints.0 != endpoints.1 else{throw Failure.scope}
            self.pin=pin;self.ops=operations;self.lease=lease;self.head=head
            let ordered=[endpoints.0,endpoints.1].sorted{$0.uuidString<$1.uuidString}
            first=ordered[0];second=ordered[1]
            let key=AIAnalysisSnapshot.digest(head.page.novelID+":"+first.uuidString+":"+second.uuidString)
            let zid=pin.physicalZone
            headID = .init(recordName:"cast-head-v1-"+AIAnalysisSnapshot.digest(head.page.novelID),zoneID:zid)
            terminalID = .init(recordName:"cast-terminal-v1-"+key,zoneID:zid)
            endpointIDs=Dictionary(uniqueKeysWithValues:ordered.map{($0,CKRecord.ID(recordName:"cast-person-v1-"+$0.uuidString,zoneID:zid))})
            allowed=Set(Array(endpointIDs.values)+[headID,terminalID])
            wire=try Wire(pin:pin,run:run,entitlements:entitlements,lease:{false},privateAccount:{throw Failure.scope},
                supportsAtomicZone:{_ in false},fetch:{_ in throw Failure.scope},save:{_,_,_ in throw Failure.scope})
        }
        private func check() async throws {
            try Task.checkCancellation()
            guard lease(),try await ops.account()==pin.account,lease() else{throw Failure.scope}
            try Task.checkCancellation()
        }
        private func requireID(_ id:CKRecord.ID)throws {
            guard allowed.contains(id),id.zoneID==pin.physicalZone,lease() else{throw Failure.scope}
        }
        private func fetch(_ id:CKRecord.ID) async throws -> CKRecord {
            try await check();try requireID(id)
            return try await ops.fetch(id)
        }
        private func decode<T:Codable>(_ type:T.Type,row:CKRecord,id:CKRecord.ID)throws->T {
            try requireID(id)
            guard row.recordID==id,row.recordType=="ManualDialogueAIReviewSmokeOperationV1",
                  Set(row.allKeys())==["schemaVersion","payload"],row["schemaVersion"] as? NSNumber==NSNumber(value:1),
                  let tag=row.recordChangeTag,!tag.isEmpty,tag.utf8.count<=1024,
                  let encoded=row["payload"] as? Data,encoded.count<=8192 else{throw Failure.collision}
            let value=try JSONDecoder().decode(type,from:encoded)
            guard try IsolatedCurrentPersonMerge.encode(value)==encoded else{throw Failure.collision}
            return value
        }
        private func digest<T:Encodable>(_ value:T)throws->String {
            try AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver.digest(IsolatedCurrentPersonMerge.encode(value))
        }
        private func ordered(_ id:UUID)throws->CKRecord.ID {
            guard let record=endpointIDs[id] else{throw Failure.scope}
            return record
        }
        /// Exact caller-selected initial records only, for explicit Lab fixture
        /// creation. This does not send or create a zone.
        func initialRows(_ realm:Realm, epoch:Epoch)throws->[CKRecord] {
            guard !realm.isInWriteTransaction else{throw Failure.scope}
            let cast=try IsolatedCurrentPersonMerge.cast(realm,novel:head.page.novelID)
            guard cast.head==head,cast.epoch==epoch,epoch.revision==1 else{throw Failure.stale}
            try IsolatedCurrentPersonMerge.verifyActive(realm,head:head)
            let (a,b)=try IsolatedCurrentPersonMerge.endpoints(realm,novel:head.page.novelID,source:first,target:second)
            return [try wire.record(Row(format:1,head:head,epoch:epoch),id:headID),
                    try wire.record(EndpointRecord(format:1,value:Endpoint(a),terminal:nil),id:ordered(first)),
                    try wire.record(EndpointRecord(format:1,value:Endpoint(b),terminal:nil),id:ordered(second))]
        }
        private func staged(_ realm:Realm,plan:Plan)throws->(older: [Endpoint], newer: [Endpoint]) {
            let scope=try IsolatedCurrentPersonMerge.cast(realm,novel:head.page.novelID)
            guard plan.version==1,plan.head==head,scope.head==head,scope.epoch==plan.before,
                  Set([plan.source,plan.target])==Set([first,second]),
                  plan.before.revision==1,plan.after.revision==2,plan.before.nonce != plan.after.nonce,
                  plan.modification.timeIntervalSinceReferenceDate.isFinite else{throw Failure.stale}
            try IsolatedCurrentPersonMerge.verifyActive(realm,head:head)
            let (s,t)=try IsolatedCurrentPersonMerge.endpoints(realm,novel:scope.novel,source:plan.source,target:plan.target)
            let source=Endpoint(s),target=Endpoint(t)
            guard try digest(source)==plan.sourceDigest,try digest(target)==plan.targetDigest,
                  try ManualPersonMaintenance.preview(realm:realm,novelID:scope.novel,sourceID:s.id,targetID:t.id).voiceChoices.contains(plan.voice),
                  plan.voice.isEmpty || AIAnalysisRealmStore.hasValidSpeechSetting(plan.voice,realm:realm) else{throw Failure.stale}
            let aliases=try ManualPersonMaintenance.mergedAliases(realm:realm,source:s,target:t,checkCanonical:true)
            let newSource=RealmManualDialoguePerson(value:s),newTarget=RealmManualDialoguePerson(value:t)
            newSource.isDeleted=true;newSource.updatedDate=plan.modification
            newTarget.aliasesJSON=aliases;newTarget.speakerID=plan.voice;newTarget.updatedDate=plan.modification
            return ([source,target],[Endpoint(newSource),Endpoint(newTarget)])
        }
        /// Publish once against four exact IDs and opaque current change tags.
        /// Never rebase a stale human selection or loop a conflicting commit.
        func commit(_ plan:Plan, from realm:Realm) async throws -> Admission {
            guard !busy else{throw Failure.scope}
            busy=true;defer{busy=false}
            let candidate=try staged(realm,plan:plan)
            try await check()
            guard try await ops.atomic(pin.physicalZone) else{throw Failure.scope}
            let source=try ordered(plan.source),target=try ordered(plan.target)
            let h=try await fetch(headID),s=try await fetch(source),t=try await fetch(target)
            let before=try decode(Row.self,row:h,id:headID)
            let oldSource=try decode(EndpointRecord.self,row:s,id:source),oldTarget=try decode(EndpointRecord.self,row:t,id:target)
            guard before == Row(format:1,head:head,epoch:plan.before),
                  oldSource==EndpointRecord(format:1,value:candidate.older[0],terminal:nil),!oldSource.value.deleted,
                  oldTarget==EndpointRecord(format:1,value:candidate.older[1],terminal:nil),!oldTarget.value.deleted
            else{throw Failure.stale}
            do{_ = try await fetch(terminalID);throw Failure.stale}
            catch let error as CKError where error.code == .unknownItem {}
            try await check()
            guard try staged(realm,plan:plan).older==candidate.older else{throw Failure.stale}
            let after=Row(format:1,head:head,epoch:plan.after)
            let redirect=Terminal(format:1,head:head,source:plan.source,target:plan.target,before:plan.before,after:plan.after,
                sourceBefore:plan.sourceDigest,targetBefore:plan.targetDigest,sourceAfter:try digest(candidate.newer[0]),
                targetAfter:try digest(candidate.newer[1]))
            let tags=[headID:h.recordChangeTag,source:s.recordChangeTag,target:t.recordChangeTag]
            let terminalSource=EndpointRecord(format:1,value:candidate.newer[0],terminal:.init(target:plan.target,epoch:plan.after))
            let updatedTarget=EndpointRecord(format:1,value:candidate.newer[1],terminal:nil)
            let rows=[try wire.record(after,id:headID,preserving:h),try wire.record(terminalSource,id:source,preserving:s),
                try wire.record(updatedTarget,id:target,preserving:t),try wire.record(redirect,id:terminalID)]
            guard Set(rows.map(\.recordID))==allowed else{throw Failure.scope}
            let result:[CKRecord.ID:Result<CKRecord,Error>]
            do {result=try await ops.save(rows,.ifServerRecordUnchanged,true)}
            catch let error as CKError {
                if error.code == .serverRecordChanged {throw Failure.stale}
                if error.code == .partialFailure, let items=error.partialErrorsByItemID {
                    let matching=items.compactMap { key, value -> CKError.Code? in
                        guard let id=key.base as? CKRecord.ID,allowed.contains(id) else{return nil}
                        return (value as? CKError)?.code
                    }
                    if matching.count==items.count,matching.contains(.serverRecordChanged),
                       matching.allSatisfy({$0 == .serverRecordChanged || $0 == .batchRequestFailed}) {throw Failure.stale}
                }
                throw error
            }
            guard Set(result.keys)==allowed else{throw Failure.stale}
            let codes=result.values.compactMap { if case .failure(let e)=$0 {return (e as? CKError)?.code}; return nil }
            if codes.contains(.serverRecordChanged),codes.count==allowed.count,
               codes.allSatisfy({$0 == .serverRecordChanged || $0 == .batchRequestFailed}) {throw Failure.stale}
            for id in allowed {
                guard let saved=try result[id]?.get(),let tag=saved.recordChangeTag,!tag.isEmpty,tag != (tags[id] ?? nil)
                else{throw Failure.stale}
            }
            let visible=try await readAdmission()
            guard visible.plan==plan else{throw Failure.stale}
            return visible
        }

        /// This explicitly selected trial receiver must acquire the terminal
        /// result before considering any late slot that references either endpoint.
        func receiveAfterTerminal(_ payload:Data, into realm:Realm, acknowledge:(String)throws->Void) async throws {
            guard try AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort.decode(payload).head==head else{throw Failure.scope}
            let remote=try await readAdmission()
            try IsolatedCurrentPersonMerge.apply(realm,admission:remote)
            try AIAnalysisRealmStore.IsolatedAuthoredPhaseReceiver(realm:realm).receive({payload},acknowledge:acknowledge)
        }
        
        /// After restart, derive the single admission from the terminal
        /// descriptor and independently authenticated current endpoint rows.
        /// Later edits that change that authoritative result cause a hold.
        func readAdmission() async throws -> Admission {
            let firstHead=try await fetch(headID), tag=firstHead.recordChangeTag
            let current=try decode(Row.self,row:firstHead,id:headID)
            guard current.format==1,current.head==head,current.epoch.revision==2 else{throw Failure.stale}
            let marker=try decode(Terminal.self,row:await fetch(terminalID),id:terminalID)
            let sourceRecord=try ordered(marker.source),targetRecord=try ordered(marker.target)
            let from=try decode(EndpointRecord.self,row:await fetch(sourceRecord),id:sourceRecord)
            let to=try decode(EndpointRecord.self,row:await fetch(targetRecord),id:targetRecord)
            guard from.format==1,to.format==1,
                  from.terminal==EndpointRecord.Fence(target:marker.target,epoch:marker.after),to.terminal==nil else{throw Failure.collision}
            let source=from.value,target=to.value
            guard marker.format==1,marker.head==head,marker.after==current.epoch,marker.before.revision==1,
                  marker.before.nonce != marker.after.nonce,Set([marker.source,marker.target])==Set([first,second]),
                  source.id==marker.source.uuidString,target.id==marker.target.uuidString,
                  source.novel==head.page.novelID,target.novel==head.page.novelID,source.deleted,!target.deleted,
                  source.revision==target.revision,
                  try digest(source)==marker.sourceAfter,try digest(target)==marker.targetAfter,
                  [marker.sourceBefore,marker.targetBefore].allSatisfy({$0.utf8.count==64 &&
                      $0.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)})})
            else{throw Failure.collision}
            let modification=Double(bitPattern:target.revision)
            guard modification.isFinite else{throw Failure.collision}
            let verified=try await fetch(headID)
            guard verified.recordChangeTag==tag,try decode(Row.self,row:verified,id:headID)==current else{throw Failure.stale}
            try await check()
            return Admission(.init(version:1,head:head,source:marker.source,target:marker.target,before:marker.before,after:marker.after,
                sourceDigest:marker.sourceBefore,targetDigest:marker.targetBefore,voice:target.voice,
                modification:Date(timeIntervalSinceReferenceDate:modification)),endpointProof:(marker.sourceAfter,marker.targetAfter))
        }
    }
}
#endif

extension AIAnalysisRealmStore {
    /// Isolated export and read-only planning. Not an app backup section,
    /// migration, restore writer, or permission to enable iCloud.
    enum IsolatedReviewCheckpoint {
        struct Evidence:Codable,Equatable {
            let personID:String,name:String,quote:String
            let reason:String?
        }
        struct Receipt:Codable,Equatable {
            let id:String,runID:String,chapter:Int,hash:String,rule:String
            let phase:AIAnalysisMode
            let disposition:String
            let people:[String],assignments:[String],evidence:[Evidence]
        }
        struct VoiceReference:Codable,Equatable {
            let id:String,proof:String
        }
        struct Person:Codable,Equatable {
            let id:String,name:String,aliases:[String],origin:String,state:String
            let updated:Date?
            let avatarJSON:String?
            let voice:VoiceReference?
        }
        struct Assignment:Codable,Equatable {
            let id:String,personID:String,origin:String,state:String
            let chapter:Int,hash:String,location:Int,length:Int
            let updated:Date?
            let voice:VoiceReference?
            var range:NSRange {.init(location:location,length:length)}
        }
        struct Guard:Codable,Equatable {
            let id:String,chapter:Int,hash:String,rule:String,location:Int,length:Int
            var range:NSRange {.init(location:location,length:length)}
        }
        struct Archive:Codable,Equatable {
            let version:Int,novelID:String
            let receipts:[Receipt],people:[Person],assignments:[Assignment],guards:[Guard]
            let hasWithheldReviewValues:Bool?
        }
        enum Failure:Error,Equatable {case notIsolated,invalidArchive,unsupportedVersion,unapprovedOrChangedPlan}
        enum Issue:Equatable,Hashable {case staleChapter(Int),manualConflict(String),missingPerson(String),missingAssignment(String),withheldReviewValues,avatarUnavailable(String),voiceUnavailable(String)}
        struct Plan:Equatable {
            let issues:Set<Issue>
            fileprivate let digest:String,destination:String
            var canPrepareRestore:Bool {issues.isEmpty}
        }
        private static let limit=16*1024*1024
        private static let states:Set<String>=[pendingState,rejectedState]
        private static func validRange(_ location:Int,_ length:Int)->Bool {
            location>=0 && length>0 && location<=Int.max-length
        }
        private static func classifiedAvatar(_ json:String)->ManualDialogueAvatarStyle? {
            guard let style=ManualDialogueAvatarStyle.decode(json),
                  let fields=(try? JSONSerialization.jsonObject(with:Data(json.utf8))) as? [String:Any],
                  Set(fields.keys).isSubset(of:["artwork","shape","background","ink","face","border","faceColorEnabled","userImageID","eyewear"]),
                  [style.background,style.ink,style.face,style.border ?? 0].allSatisfy({0...0xffffff ~= $0}) else{return nil}
            if style.userImageID==nil,let eyewear=style.eyewear,eyewear != .none,!ManualDialogueEyewear.supports(style){return nil}
            return style
        }
        private static func voiceReference(_ id:String,realm:Realm)->VoiceReference? {
            guard !id.isEmpty,let row=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id),
                  !row.isDeleted,row.type=="AVSpeechSynthesizer" else{return nil}
            // Only scalar system voice configuration: no model/audio payload
            // availability inferred from same name or other engine record.
            let values=[row.type,row.locale,row.voiceIdentifier,String(row.pitch),String(row.rate),String(row.volume),row.irodoriFallbackVoiceIdentifier]
            let proof=AIAnalysisSnapshot.digest(values.map{String($0.utf8.count)+":"+$0}.joined())
            return .init(id:id,proof:proof)
        }
        private static func validate(_ data:Archive)throws {
            guard data.version==1 else{throw Failure.unsupportedVersion}
            guard !data.novelID.isEmpty,data.novelID.utf8.count<=2048,
                  !data.receipts.isEmpty, data.receipts.count<=10_000 else{throw Failure.invalidArchive}
            let receiptIDs=Set(data.receipts.map(\.id)),personIDs=Set(data.people.map(\.id))
            guard receiptIDs.count==data.receipts.count,personIDs.count==data.people.count,
                  Set(data.assignments.map(\.id)).count==data.assignments.count,
                  Set(data.guards.map(\.id)).count==data.guards.count else{throw Failure.invalidArchive}
            let owners=Dictionary(uniqueKeysWithValues:data.receipts.map{($0.id,$0)})
            for row in data.receipts {
                guard row.chapter>0,["pending","confirmed","rejected"].contains(row.disposition),
                      row.id==pendingPhaseID(novelID:data.novelID,chapter:row.chapter,contentHash:row.hash,rule:row.rule,mode:row.phase),
                      row.hash.utf8.count==64,DialogueDetectionRule(rawValue:row.rule) != nil,
                      Set(row.people).count==row.people.count,Set(row.assignments).count==row.assignments.count,
                      row.phase == .people ? row.assignments.isEmpty:row.evidence.isEmpty,
                      row.evidence.allSatisfy({ !$0.name.isEmpty && $0.quote.count<=500 && $0.quote.contains($0.name) && ($0.reason?.utf8.count ?? 0)<=2048 })
                else{throw Failure.invalidArchive}
            }
            for row in data.people {
                guard !row.id.isEmpty,states.contains(row.state),owners[row.origin]?.phase == .people,
                      owners[row.origin]?.people.contains(row.id)==true,
                      (try? CharacterAliases.name(row.name))==row.name,
                      (try? CharacterAliases.encode(row.aliases,canonical:row.name)) != nil else{throw Failure.invalidArchive}
            }
            for row in data.assignments {
                guard !row.id.isEmpty,!row.personID.isEmpty,states.contains(row.state),validRange(row.location,row.length),
                      let owner=owners[row.origin],owner.phase == .dialogue,owner.assignments.contains(row.id),
                      owner.people.contains(row.personID),owner.chapter==row.chapter,owner.hash==row.hash
                else{throw Failure.invalidArchive}
            }
            for row in data.guards {
                guard row.chapter>0,row.hash.utf8.count==64,DialogueDetectionRule(rawValue:row.rule) != nil,
                      validRange(row.location,row.length),
                      row.id==autoGuardID(novelID:data.novelID,chapter:row.chapter,hash:row.hash,range:row.range)
                else{throw Failure.invalidArchive}
            }
        }

        static func inventory(realm:Realm,novelID:String)throws->Archive {
            guard realm.configuration.inMemoryIdentifier != nil,!realm.isInWriteTransaction else{throw Failure.notIsolated}
            var hasWithheld=false
            let receipts=try realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@",novelID).map{row -> Receipt in
                guard let phase=AIAnalysisMode(rawValue:row.phase),
                      row.projectedAssignmentOwnersJSON.isEmpty ||
                        (try? JSONDecoder().decode([String:String].self,from:Data(row.projectedAssignmentOwnersJSON.utf8)).isEmpty)==true
                else{throw Failure.invalidArchive}
                let evidence=try JSONDecoder().decode([AIBatchExistingDetection].self,from:Data(row.evidenceJSON.utf8))
                if evidence.contains(where:{$0.recommendation != nil}) {hasWithheld=true}
                return .init(id:row.id,runID:row.runID,chapter:row.chapter,hash:row.contentHash,rule:row.ruleIdentity,
                    phase:phase,disposition:row.disposition,people:try ids(row.personIDsJSON),assignments:try ids(row.assignmentIDsJSON),
                    evidence:evidence.map{.init(personID:$0.personID,name:$0.name,quote:$0.evidence,reason:$0.reason)})
            }.sorted{$0.id<$1.id}
            let people=try realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != ''",novelID).map{row in
                let voice=voiceReference(row.speakerID,realm:realm)
                if !row.speakerID.isEmpty && voice==nil {hasWithheld=true}
                let avatar=row.avatarStyleJSON.isEmpty ? nil:row.avatarStyleJSON
                return Person(id:row.id,name:row.name,aliases:try CharacterAliases.decode(row.aliasesJSON,canonical:row.name),
                       origin:row.aiReviewOrigin,state:row.aiReviewState,updated:row.updatedDate,avatarJSON:avatar,voice:voice)
            }.sorted{$0.id<$1.id}
            let assignments=try realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != ''",novelID).map{row -> Assignment in
                guard row.kind=="person" else{throw Failure.invalidArchive}
                let voice=voiceReference(row.speakerID,realm:realm)
                if !row.speakerID.isEmpty && voice==nil {hasWithheld=true}
                return .init(id:row.id,personID:row.personID,origin:row.aiReviewOrigin,state:row.aiReviewState,
                             chapter:row.chapterNumber,hash:row.contentHash,location:row.location,length:row.length,updated:row.updatedDate,voice:voice)
            }.sorted{$0.id<$1.id}
            // This existing model stores only a digest. Enumerate provable
            // current slots in receipt pages; never assume a stale digest's scope.
            var guards:[String:Guard]=[:]
            for receipt in receipts {
                guard let story=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:receipt.chapter),
                      ManualDialogueDetector.hash(story.content)==receipt.hash,
                      let rule=DialogueDetectionRule(rawValue:receipt.rule) else{continue}
                for quote in ManualDialogueDetector.candidates(story.content,rule:rule) {
                    let id=autoGuardID(novelID:novelID,chapter:receipt.chapter,hash:receipt.hash,range:quote.range)
                    if realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:id) != nil {
                        guards[id] = .init(id:id,chapter:receipt.chapter,hash:receipt.hash,rule:receipt.rule,
                                           location:quote.range.location,length:quote.range.length)
                    }
                }
            }
            let result=Archive(version:1,novelID:novelID,receipts:receipts,people:people,assignments:assignments,
                               guards:guards.values.sorted{$0.id<$1.id},hasWithheldReviewValues:hasWithheld)
            try validate(result)
            return result
        }

        static func encode(_ archive:Archive)throws->Data {
            try validate(archive)
            let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
            let bytes=try encoder.encode(archive)
            guard bytes.count<=limit else{throw Failure.invalidArchive}
            return bytes
        }

        static func decode(_ bytes:Data)throws->Archive {
            guard bytes.count<=limit else{throw Failure.invalidArchive}
            let archive=try JSONDecoder().decode(Archive.self,from:bytes)
            try validate(archive)
            return archive
        }

        static func plan(_ archive:Archive,against realm:Realm)throws->Plan {
            guard !realm.isInWriteTransaction else{throw Failure.notIsolated}
            return try checkPlan(archive,against:realm)
        }
        private static func checkPlan(_ archive:Archive,against realm:Realm)throws->Plan {
            guard let destination=realm.configuration.inMemoryIdentifier else{throw Failure.notIsolated}
            let digest=AIAnalysisSnapshot.digest(String(decoding:try encode(archive),as:UTF8.self))
            var issues=Set<Issue>()
            if archive.hasWithheldReviewValues != false || archive.people.contains(where:{$0.updated==nil}) ||
                archive.assignments.contains(where:{$0.updated==nil}) {issues.insert(.withheldReviewValues)}
            let archiveSlotsWithGuard=Set(archive.guards.map(\.id))
            let archivedAssignments=Set(archive.assignments.map(\.id))
            let novel=archive.novelID,archivedPeople=Set(archive.people.map(\.id))
            let owners=Dictionary(uniqueKeysWithValues:archive.receipts.map{($0.id,$0)})
            func live(_ chapter:Int,_ hash:String,_ rule:String,phase:AIAnalysisMode)->String? {
                guard (try? batchRule(realm:realm,novelID:novel,allowUnconfigured:phase == .people)) == rule,
                      let story=DialogueRuleStore.persistedStory(realm:realm,novelID:novel,chapter:chapter),
                      ManualDialogueDetector.hash(story.content)==hash else{issues.insert(.staleChapter(chapter));return nil}
                return story.content
            }
            func personExists(_ id:String) {
                guard !archivedPeople.contains(id) else{return}
                if let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),
                   !person.isDeleted,person.novelID==novel,person.aiReviewState.isEmpty{return}
                issues.insert(.missingPerson(id))
            }
            for receipt in archive.receipts {
                guard let content=live(receipt.chapter,receipt.hash,receipt.rule,phase:receipt.phase) else{continue}
                if !receipt.evidence.allSatisfy({content.range(of:$0.quote,options:.literal) != nil}){issues.insert(.staleChapter(receipt.chapter))}
                for id in receipt.people {personExists(id)}
                if receipt.disposition==pendingState {
                    for id in receipt.assignments where !archivedAssignments.contains(id) {
                        guard let present=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:id),
                              !present.isDeleted,present.novelID==novel,present.chapterNumber==receipt.chapter,
                              present.contentHash==receipt.hash,present.aiReviewState.isEmpty else {
                            issues.insert(.missingAssignment(id));continue
                        }
                    }
                }
                if let prior=realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:receipt.id) {
                    let priorPeople=(try? ids(prior.personIDsJSON)).map(Set.init)
                    let priorAssignments=(try? ids(prior.assignmentIDsJSON)).map(Set.init)
                    let priorEvidence=(try? JSONDecoder().decode([AIBatchExistingDetection].self,from:Data(prior.evidenceJSON.utf8)))?.map {
                        Evidence(personID:$0.personID,name:$0.name,quote:$0.evidence,reason:$0.reason)
                    }
                    if prior.runID != receipt.runID || prior.disposition != receipt.disposition ||
                       priorPeople != Set(receipt.people) || priorAssignments != Set(receipt.assignments) || priorEvidence != receipt.evidence {
                        issues.insert(.manualConflict(receipt.id))
                    }
                }
            }
            func requireVoice(_ reference:VoiceReference?) {
                guard let reference else{return}
                if voiceReference(reference.id,realm:realm) != reference {issues.insert(.voiceUnavailable(reference.id))}
            }
            for row in archive.people {
                if let avatar=row.avatarJSON {
                    if let style=classifiedAvatar(avatar),style.userImageID==nil { /* exact supported built-in */ }
                    else {issues.insert(.avatarUnavailable(row.id))}
                }
                requireVoice(row.voice)
                if let existing=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:row.id),
                   existing.isDeleted || existing.novelID != novel || existing.aiReviewOrigin != row.origin ||
                    existing.aiReviewState != row.state || existing.name != row.name ||
                    existing.avatarStyleJSON != (row.avatarJSON ?? "") || existing.speakerID != (row.voice?.id ?? "") ||
                    (try? CharacterAliases.decode(existing.aliasesJSON,canonical:existing.name)) != row.aliases {
                    issues.insert(.manualConflict(row.id))
                }
                let peers=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState != %@ AND id != %@",novel,rejectedState,row.id)
                for other in peers {
                    let aliases=try CharacterAliases.decode(other.aliasesJSON,canonical:other.name)
                    if !AIPersonMatching.exact(row.name,in:[.init(id:other.id,name:other.name,speakerID:other.speakerID,aliases:aliases)]).isEmpty {
                        issues.insert(.manualConflict(row.id));break
                    }
                }
            }
            for row in archive.assignments {
                requireVoice(row.voice)
                guard let owner=owners[row.origin],let content=live(row.chapter,row.hash,owner.rule,phase:.dialogue),
                      let rule=DialogueDetectionRule(rawValue:owner.rule),
                      ManualDialogueDetector.candidates(content,rule:rule).contains(where:{$0.range==row.range}) else{
                    issues.insert(.staleChapter(row.chapter));continue
                }
                personExists(row.personID)
                let protected=autoGuardID(novelID:novel,chapter:row.chapter,hash:row.hash,range:row.range)
                if row.state==pendingState && (archiveSlotsWithGuard.contains(protected) ||
                    realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:protected) != nil) {
                    issues.insert(.manualConflict(row.id))
                }
                if let prior=realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:row.id),
                   prior.isDeleted || prior.novelID != novel || prior.aiReviewOrigin != row.origin ||
                    prior.aiReviewState != row.state || prior.personID != row.personID || prior.speakerID != (row.voice?.id ?? "") ||
                    prior.chapterNumber != row.chapter || prior.contentHash != row.hash || prior.location != row.location || prior.length != row.length {
                    issues.insert(.manualConflict(row.id))
                }
                if !realm.objects(RealmManualDialogueAssignment.self).filter(
                    "novelID = %@ AND chapterNumber = %@ AND contentHash = %@ AND location = %@ AND length = %@ AND isDeleted = false AND aiReviewState != %@ AND id != %@",
                    novel,row.chapter,row.hash,row.location,row.length,rejectedState,row.id).isEmpty {
                    issues.insert(.manualConflict(row.id))
                }
            }
            for row in archive.guards {
                if let content=live(row.chapter,row.hash,row.rule,phase:.dialogue),
                   let rule=DialogueDetectionRule(rawValue:row.rule),
                   !ManualDialogueDetector.candidates(content,rule:rule).contains(where:{$0.range==row.range}) {
                    issues.insert(.staleChapter(row.chapter))
                }
            }
            return .init(issues:issues,digest:digest,destination:destination)
        }

        /// The caller must explicitly approve this exact archive and target
        /// plan. Revalidation and all writes occur in one synthetic commit.
        @discardableResult static func restore(_ archive:Archive,approved:Plan,into realm:Realm,
                                                beforeCommit:()throws->Void={})throws->Int {
            #if DEBUG
            guard realm.configuration.inMemoryIdentifier != nil,!realm.isInWriteTransaction else{throw Failure.notIsolated}
            guard approved.canPrepareRestore else{throw Failure.unapprovedOrChangedPlan}
            return try realm.write {
                guard try checkPlan(archive,against:realm)==approved else{throw Failure.unapprovedOrChangedPlan}
                var inserted=0
                for row in archive.people where realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:row.id)==nil {
                    guard let updated=row.updated else{throw Failure.unapprovedOrChangedPlan}
                    let p=RealmManualDialoguePerson()
                    p.id=row.id;p.novelID=archive.novelID;p.name=row.name
                    p.aliasesJSON=try CharacterAliases.encode(row.aliases,canonical:row.name)
                    p.aiReviewOrigin=row.origin;p.aiReviewState=row.state;p.updatedDate=updated
                    p.avatarStyleJSON=row.avatarJSON ?? "";p.speakerID=row.voice?.id ?? ""
                    realm.add(p);inserted+=1
                }
                for row in archive.assignments where realm.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:row.id)==nil {
                    guard let updated=row.updated else{throw Failure.unapprovedOrChangedPlan}
                    let a=RealmManualDialogueAssignment()
                    a.id=row.id;a.novelID=archive.novelID;a.kind="person";a.personID=row.personID
                    a.chapterNumber=row.chapter;a.contentHash=row.hash;a.location=row.location;a.length=row.length
                    a.aiReviewOrigin=row.origin;a.aiReviewState=row.state;a.updatedDate=updated;a.speakerID=row.voice?.id ?? ""
                    realm.add(a);inserted+=1
                }
                for row in archive.guards where realm.object(ofType:RealmManualDialogueAutoGuard.self,forPrimaryKey:row.id)==nil {
                    let guardRow=RealmManualDialogueAutoGuard();guardRow.id=row.id;realm.add(guardRow);inserted+=1
                }
                let encoder=JSONEncoder()
                for row in archive.receipts where realm.object(ofType:RealmManualDialogueAIPhaseReceipt.self,forPrimaryKey:row.id)==nil {
                    let r=RealmManualDialogueAIPhaseReceipt()
                    r.id=row.id;r.novelID=archive.novelID;r.runID=row.runID;r.chapter=row.chapter
                    r.ruleIdentity=row.rule;r.contentHash=row.hash;r.phase=row.phase.rawValue;r.disposition=row.disposition
                    r.personIDsJSON=try ids(row.people);r.assignmentIDsJSON=try ids(row.assignments)
                    r.evidenceJSON=String(decoding:try encoder.encode(row.evidence.map {
                        AIBatchExistingDetection(personID:$0.personID,name:$0.name,evidence:$0.quote,recommendation:nil,reason:$0.reason)
                    }),as:UTF8.self)
                    realm.add(r);inserted+=1
                }
                try beforeCommit()
                return inserted
            }
            #else
            throw Failure.notIsolated
            #endif
        }
    }
}

#if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
enum DeveloperAuthoredProfile {
    static let bundleID = "com.limuraproducts.novelspeaker.local-authored-preview"
    static let fileName = "authored-preview-local.realm"
    static let bookPrefix = "synthetic-authored-profile-"
    static var selectedBundle: Bool { Bundle.main.bundleIdentifier == bundleID }

    static var localOnly: Bool {
        guard selectedBundle,
              Bundle.main.object(forInfoDictionaryKey: "IrodoriLocalPreviewIsolated") as? Bool == true,
              !UserDefaults.standard.bool(forKey: RealmUtil.UseCloudRealmKey),
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.limuraproducts.novelspeaker") == nil,
              let cloud = RealmUtil.GetCloudRealmFilePath(), !FileManager.default.fileExists(atPath: cloud.path)
        else { return false }
        return true
    }
    static var offersCreation: Bool { localOnly && ProcessInfo.processInfo.arguments.contains("-IrodoriEnableLocalAuthoredPreview") }

    static func permits(_ realm: Realm) -> Bool {
        guard localOnly, realm.configuration.syncConfiguration == nil,
              let expected = RealmUtil.GetLocalRealmFilePath(), let actual = realm.configuration.fileURL else { return false }
        return expected.resolvingSymlinksInPath().standardizedFileURL == actual.resolvingSymlinksInPath().standardizedFileURL
    }

    static var preflightDescription: String {
        NSLocalizedString("AuthoredPreview_Preflight",
            value: "This local-only developer profile can create a new test book. Existing books and iCloud are not used. The current backup format cannot preserve the test book’s managed dialogue state.",
            comment: "Explicit local developer preview preflight")
    }

    static func canCreate(realm: Realm, profileAllowed: Bool, explicitlyRequested: Bool) -> Bool {
        guard profileAllowed, explicitlyRequested, realm.configuration.syncConfiguration == nil else { return false }
        return realm.schema.objectSchema.contains { $0.className == AIReviewBodyAuthorityRecord.className() }
    }

    static func createConfirmed(in realm: Realm) throws -> String {
        guard canCreate(realm: realm, profileAllowed: permits(realm), explicitlyRequested: offersCreation) else { throw AIAnalysisError.stale }
        return try createFreshTestBook(in: realm)
    }

    // Does not accept a caller-selected novel, body or original Realm.
    static func createFreshTestBook(in realm: Realm) throws -> String {
        guard IsolatedCurrentStateFixture.permits(realm), realm.configuration.inMemoryIdentifier == nil else { throw AIAnalysisError.stale }
        let novelID = bookPrefix + UUID().uuidString
        let content = "春子は言った。「おはよう」\n太郎は答えた。「おはよう」"
        try realm.write {
            guard realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID) == nil,
                  realm.objects(RealmManualDialogueAIOutboundIntent.self).filter("transferred = false").isEmpty else { throw AIAnalysisError.stale }
            let book = RealmNovel(); book.novelID = novelID; book.type = .UserCreated
            book.title = NSLocalizedString("AuthoredPreview_TestBook", value: "Local dialogue preview test book", comment: "Synthetic preview book")
            book.dialogueDetectionRuleRaw = DialogueDetectionRule.japanese.rawValue
            book.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
            realm.add(book)
            let story = Story(url: "", subtitle: "", content: content, novelID: novelID, chapterNumber: 1, downloadDate: Date())
            let bulk = RealmStoryBulk(); bulk.id = RealmStoryBulk.CreateUniqueBulkID(novelID: novelID, chapterNumber: 1)
            bulk.novelID = novelID; bulk.chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: bulk.id)
            let initial = try JSONEncoder().encode([story])
            guard let encoded = NiftyUtility.compress(data: initial),
                  let asset = CreamAsset.create(objectID: UUID().uuidString, propName: "authored-preview", data: encoded),
                  asset.storedData() == encoded else { throw AIAnalysisError.stale }
            bulk.storyListAsset = asset
            realm.add(bulk)
            let head = AIAnalysisRealmStore.IsolatedBodyRetirement.Head(page: .init(novelID: novelID,
                chapter: 1, contentHash: ManualDialogueDetector.hash(content), ruleIdentity: DialogueDetectionRule.japanese.rawValue),
                version: 1, token: UUID())
            let authority = try AIAnalysisRealmStore.IsolatedBodyRetirement(realm: realm, authorizedHead: head)
            try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority, head: head)
        }
        return novelID
    }

    static func hasManagedBook(_ realm: Realm, novel: String) -> Bool {
        permits(realm) && novel.hasPrefix(bookPrefix) &&
            RealmNovel.SearchNovelWith(realm: realm, novelID: novel) != nil
    }
}
#endif

#if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
/// Explicit synthetic file-domain capability. A URL supplied by the caller,
/// the ordinary app database, or an old copy cannot register itself. A fresh
/// encrypted temporary file is created only for an isolated simulator test.
final class IsolatedCurrentStateFixture {
    private static let lock = NSLock()
    private static var files: [String: Data] = [:]
    private let directory: URL
    private let config: Realm.Configuration

    private var removeOnRelease = true
    init(objectTypes: [ObjectBase.Type]) throws {
        let nonce = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ai-current-state-" + nonce, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var entropy = SystemRandomNumberGenerator()
        let key = Data((0..<64).map { _ in UInt8.random(in: .min ... .max, using: &entropy) })
        let file = directory.appendingPathComponent("fixture.realm")
        self.directory = directory
        self.config = .init(fileURL: file, encryptionKey: key, schemaVersion: RealmUtil.currentSchemaVersion, objectTypes: objectTypes)
        Self.lock.lock(); Self.files[file.resolvingSymlinksInPath().path] = key; Self.lock.unlock()
    }

    #if KOTO_OFFLINE_PENDING_PREVIEW && DEBUG && targetEnvironment(simulator)
    static func acceptsTrialDirectory(_ directory: URL) -> Bool {
        #if KOTO_AUTHORED_SYNC_LAB
        let alternateBundle = "com.limuraproducts.cloudkitoperationlab"
        #else
        let alternateBundle = "com.limuraproducts.kotosekai.offlinependingpreview"
        #endif
        guard Bundle.main.bundleIdentifier == alternateBundle,
              ProcessInfo.processInfo.environment["REALM_DISABLE_UPDATE_CHECKER"] == "1",
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return false }
        #if KOTO_AUTHORED_SYNC_LAB && !KOTO_AUTHORED_SYNC_LAB_PEOPLE
        let names = ["OfflineDialogueTrialV1"]
        #elseif KOTO_AUTHORED_SYNC_LAB
        let names = ["OfflineDialogueTrialV1","OfflinePeopleTrialV1"]
        #else
        let names = ["OfflineDialogueTrialV1","OfflinePeopleTrialV1","OfflineCastTrialV1","OfflineUnifiedAuthoredTrialV1"]
        #endif
        let expected = names.map { support.appendingPathComponent($0,isDirectory:true).resolvingSymlinksInPath().standardizedFileURL.path }
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        return resolved.path == directory.standardizedFileURL.path &&
            expected.contains(resolved.deletingLastPathComponent().path) &&
            resolved.lastPathComponent.hasPrefix("ai-current-state-")
    }
    init(objectTypes: [ObjectBase.Type], trialDirectory: URL, reopen: Bool) throws {
        guard Self.acceptsTrialDirectory(trialDirectory) else { throw AIAnalysisError.stale }
        let file = trialDirectory.appendingPathComponent("fixture.realm")
        let keyFile = trialDirectory.appendingPathComponent("scratch.key")
        let fm=FileManager.default
        let key: Data
        if reopen {
            guard fm.fileExists(atPath:file.path),
                  file.resolvingSymlinksInPath().path == file.standardizedFileURL.path,
                  keyFile.resolvingSymlinksInPath().path == keyFile.standardizedFileURL.path,
                  try keyFile.resourceValues(forKeys:[.fileSizeKey]).fileSize == 64 else { throw AIAnalysisError.stale }
            key=try Data(contentsOf:keyFile)
            guard key.count==64 else { throw AIAnalysisError.stale }
        } else {
            try fm.createDirectory(at:trialDirectory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            var random=SystemRandomNumberGenerator()
            key=Data((0..<64).map{_ in UInt8.random(in:.min ... .max,using:&random)})
            try key.write(to:keyFile,options:.withoutOverwriting)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:keyFile.path)
        }
        directory=trialDirectory
        config = .init(fileURL:file,encryptionKey:key,schemaVersion:RealmUtil.currentSchemaVersion,objectTypes:objectTypes)
        removeOnRelease=false
        Self.lock.lock(); Self.files[file.resolvingSymlinksInPath().path]=key; Self.lock.unlock()
    }
    #endif
    
    func open() throws -> Realm { try Realm(configuration: config) }

    deinit {
        let path = directory.appendingPathComponent("fixture.realm").resolvingSymlinksInPath().path
        Self.lock.lock(); Self.files.removeValue(forKey: path); Self.lock.unlock()
        if removeOnRelease { try? FileManager.default.removeItem(at: directory) }
    }

    static func permits(_ realm: Realm) -> Bool {
        let config = realm.configuration
        if config.inMemoryIdentifier != nil { return true }
        #if IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.permits(realm) { return true }
        #endif
        guard let path = config.fileURL?.resolvingSymlinksInPath().path,
              let key = config.encryptionKey, config.syncConfiguration == nil else { return false }
        lock.lock(); defer { lock.unlock() }
        return files[path] == key
    }
}

extension AIAnalysisRealmStore {
    /// Current person/receipt seam for synthetic Realm only. Existing primary
    /// keys remain authoritative; no name-based coalescing or cloud routing.
    struct IsolatedCurrentPhase {
        enum Failure: Error, Equatable { case scope, stale, collision, missingReference(UUID) }
        struct Birth: Codable, Equatable {
            let id: UUID
            let name: String
            let aliases: [String]
            let avatar: ManualDialogueAvatarStyle?
            init(id: UUID, name: String, aliases: [String], avatar: ManualDialogueAvatarStyle? = nil) {
                self.id = id; self.name = name; self.aliases = aliases; self.avatar = avatar
            }
        }
        /// Validated current receipt contents, not an append-only batch log.
        /// A missing envelope is not evidence of successful empty extraction.
        struct Envelope: Codable, Equatable {
            enum Result: String, Codable { case zero, people }
            let version: Int
            let head: IsolatedBodyRetirement.Head
            let phase: AIAnalysisMode
            let attempt: UUID
            let result: Result
            let births: [Birth]
            let references: [UUID]
            let replacingRejected: UUID?
            static let limit = 128 * 1024

            func encoded() throws -> Data {
                guard version == 1, head.version > 0, head.page.valid,
                      births.count + references.count <= 256,
                      replacingRejected != attempt,
                      Set(births.map(\.id) + references).count == births.count + references.count,
                      (result == .zero && births.isEmpty && references.isEmpty) ||
                      (result == .people && phase == .people && (!births.isEmpty || !references.isEmpty))
                else { throw Failure.scope }
                for birth in births {
                    guard birth.name.utf8.count <= 256, try CharacterAliases.name(birth.name) == birth.name,
                          birth.aliases.count <= 24, birth.aliases.allSatisfy({ $0.utf8.count <= 256 }),
                          try CharacterAliases.normalized(birth.aliases, canonical: birth.name) == birth.aliases,
                          birth.avatar.map({ $0.userImageID == nil && ManualDialogueAvatar.isSelectable($0.artwork) }) ?? true
                    else { throw Failure.scope }
                }
                let normalized = Self(version: version, head: head, phase: phase, attempt: attempt, result: result,
                                      births: births.sorted { $0.id.uuidString < $1.id.uuidString },
                                      references: references.sorted { $0.uuidString < $1.uuidString },
                                      replacingRejected: replacingRejected)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(normalized)
                guard data.count <= Self.limit else { throw Failure.scope }
                return data
            }

            static func decode(_ data: Data) throws -> Self {
                guard data.count <= limit else { throw Failure.scope }
                let value = try JSONDecoder().decode(Self.self, from: data)
                // Exact canonical wire bytes, including no unknown/duplicate keys.
                guard try value.encoded() == data else { throw Failure.scope }
                return value
            }
        }

        /// No cursor here: a missing referenced person is a retryable hold, and
        /// no receipt (even zero) or partial births land before dependencies.
        func materialize(_ data: Data) throws {
            try realm.write { try materializeInsideWrite(data) }
        }

        func materializeInsideWrite(_ data: Data) throws {
            let value = try Envelope.decode(data)
            let digest = AIAnalysisSnapshot.digest(String(decoding: data, as: UTF8.self))
            try completeInsideWrite(value.head.page, value.phase, attempt: value.attempt,
                         births: value.births, people: value.references, replacingRejected: value.replacingRejected,
                         head: value.head, envelopeDigest: digest)
        }

        let realm: Realm
        init(realm: Realm) throws {
            guard IsolatedCurrentStateFixture.permits(realm) else { throw Failure.scope }
            self.realm = realm
        }
        private func identity(_ page: AIReviewCloudBoundary.PageProof, _ mode: AIAnalysisMode) throws -> String {
            guard page.valid,
                  let story = DialogueRuleStore.persistedStory(realm: realm, novelID: page.novelID, chapter: page.chapter),
                  ManualDialogueDetector.hash(story.content) == page.contentHash,
                  (try? AIAnalysisRealmStore.batchRule(realm: realm, novelID: page.novelID, allowUnconfigured: mode == .people)) == page.ruleIdentity
            else { throw Failure.stale }
            return AIAnalysisRealmStore.pendingPhaseID(novelID: page.novelID, chapter: page.chapter,
                contentHash: page.contentHash, rule: page.ruleIdentity, mode: mode)
        }

        func currentAttempt(_ page: AIReviewCloudBoundary.PageProof, _ mode: AIAnalysisMode,
                            head: IsolatedBodyRetirement.Head? = nil) throws -> UUID? {
            let key = try identity(page, mode)
            return try realm.write {
                try IsolatedBodyRetirement.fence(realm: realm, page: page, offered: head)
                guard try IsolatedBodyRetirement.owns(realm: realm, key: key, head: head),
                      let row = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: key)
                else { return nil }
                return UUID(uuidString: row.runID)
            }
        }

        func complete(_ page: AIReviewCloudBoundary.PageProof, _ mode: AIAnalysisMode, attempt: UUID,
                      births: [Birth] = [], people: [UUID] = [], replacingRejected: UUID? = nil, head: IsolatedBodyRetirement.Head? = nil,
                      envelopeDigest: String? = nil) throws {
            try realm.write {
                try completeInsideWrite(page, mode, attempt: attempt, births: births, people: people,
                    replacingRejected: replacingRejected, head: head, envelopeDigest: envelopeDigest)
            }
        }

        private func completeInsideWrite(_ page: AIReviewCloudBoundary.PageProof, _ mode: AIAnalysisMode, attempt: UUID,
                      births: [Birth] = [], people: [UUID] = [], replacingRejected: UUID? = nil, head: IsolatedBodyRetirement.Head? = nil,
                      envelopeDigest: String? = nil) throws {
            guard realm.isInWriteTransaction,
                  mode == .people || (mode == .dialogue && births.isEmpty && people.isEmpty),
                  births.count + people.count <= 2048, Set(births.map { $0.id }).count == births.count
            else { throw Failure.scope }
            try IsolatedBodyRetirement.fence(realm: realm, page: page, offered: head)
            let key = try identity(page, mode)
            let members = Set(people + births.map { $0.id }).map(\.uuidString).sorted()
            let storedReceipt = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: key)
            let owned = try IsolatedBodyRetirement.owns(realm: realm, key: key, head: head)
            // A locally present attempt must never be relabeled as the
            // new generation, even if the caller passed the new head.
            guard owned || storedReceipt?.runID != attempt.uuidString else { throw Failure.stale }
            let prior = owned ? storedReceipt : nil
            if let prior, prior.runID == attempt.uuidString {
                guard try AIAnalysisRealmStore.ids(prior.personIDsJSON) == members,
                      envelopeDigest == nil || IsolatedBodyRetirement.envelopeDigest(realm: realm, key: key, head: head) == envelopeDigest
                else { throw Failure.collision }
                return // Replay does not undo a human edit, confirmation, or rejection.
            }
            if let prior {
                guard prior.disposition == AIAnalysisRealmStore.rejectedState,
                      prior.runID == replacingRejected?.uuidString else { throw Failure.stale }
            } else if replacingRejected != nil { throw Failure.stale }
            if envelopeDigest != nil {
                for id in people {
                    guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id.uuidString) else {
                        throw Failure.missingReference(id)
                    }
                    guard person.novelID == page.novelID, !person.isDeleted,
                          person.aiReviewState != AIAnalysisRealmStore.rejectedState else { throw Failure.collision }
                }
            }
            for birth in births {
                guard !birth.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      birth.name.utf8.count <= 256,
                      realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: birth.id.uuidString) == nil
                else { throw Failure.collision }
                let person = RealmManualDialoguePerson()
                person.id = birth.id.uuidString; person.novelID = page.novelID; person.name = birth.name
                person.aliasesJSON = try CharacterAliases.encode(birth.aliases, canonical: birth.name)
                if let avatar = birth.avatar {
                    person.avatarStyleJSON = String(decoding: try JSONEncoder().encode(avatar), as: UTF8.self)
                }
                person.aiReviewState = AIAnalysisRealmStore.pendingState
                person.aiReviewOrigin = key + ":" + attempt.uuidString
                realm.add(person)
            }
            for id in members {
                guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id),
                      person.novelID == page.novelID, !person.isDeleted,
                      person.aiReviewState != AIAnalysisRealmStore.rejectedState else { throw Failure.collision }
            }
            let receipt = RealmManualDialogueAIPhaseReceipt()
            receipt.id = key; receipt.novelID = page.novelID; receipt.chapter = page.chapter
            receipt.contentHash = page.contentHash; receipt.ruleIdentity = page.ruleIdentity; receipt.phase = mode.rawValue
            receipt.runID = attempt.uuidString; receipt.disposition = AIAnalysisRealmStore.pendingState
            receipt.personIDsJSON = try AIAnalysisRealmStore.ids(members)
            realm.add(receipt, update: .modified)
            IsolatedBodyRetirement.claim(realm: realm, key: key, head: head, envelopeDigest: envelopeDigest, replacingRejected: replacingRejected)
        }

        func settle(_ page: AIReviewCloudBoundary.PageProof, _ mode: AIAnalysisMode, attempt: UUID, accept: Bool, head: IsolatedBodyRetirement.Head? = nil) throws {
            try realm.write {
                try IsolatedBodyRetirement.fence(realm: realm, page: page, offered: head)
                let key = try identity(page, mode)
                guard try IsolatedBodyRetirement.owns(realm: realm, key: key, head: head),
                      let receipt = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: key),
                      receipt.runID == attempt.uuidString,
                      try AIAnalysisRealmStore.ids(receipt.assignmentIDsJSON).isEmpty
                else { throw Failure.stale }
                let target = accept ? "confirmed" : AIAnalysisRealmStore.rejectedState
                if receipt.disposition == target { return }
                guard receipt.disposition == AIAnalysisRealmStore.pendingState else { throw Failure.stale }
                receipt.disposition = target
                let supporting = Set(try realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter(
                    "novelID = %@ AND disposition != %@", page.novelID, AIAnalysisRealmStore.rejectedState
                ).flatMap { try AIAnalysisRealmStore.ids($0.personIDsJSON) })
                let candidateReferences = accept ? [] : try currentAssignmentReferences(novelID: page.novelID)
                for id in try AIAnalysisRealmStore.ids(receipt.personIDsJSON) {
                    guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id),
                          person.novelID == page.novelID, !person.isDeleted,
                          person.aiReviewState == AIAnalysisRealmStore.pendingState,
                          person.aiReviewOrigin == key + ":" + attempt.uuidString else { continue }
                    if accept { person.aiReviewState = ""; continue }
                    let stillReferenced = !realm.objects(RealmManualDialogueAssignment.self).filter(
                        "novelID = %@ AND personID = %@ AND isDeleted = false AND aiReviewState != %@",
                        page.novelID, id, AIAnalysisRealmStore.rejectedState).isEmpty
                    if !supporting.contains(id) && !candidateReferences.contains(id) && !stillReferenced {
                        person.aiReviewState = AIAnalysisRealmStore.rejectedState
                    }
                }
            }
        }

        private func currentAssignmentReferences(novelID: String) throws -> Set<String> {
            guard realm.schema.objectSchema.contains(where: { $0.className == AIReviewCurrentAssignmentRecord.className() }) else { return [] }
            var result = Set<String>()
            for row in realm.objects(AIReviewCurrentAssignmentRecord.self) {
                guard row.payload.count <= 16 * 1024 else { throw Failure.collision }
                let stored = try AIReviewCloudBoundary.CurrentAssignment.StoredAssignment(row)
                // Linked state references are covered by the ordinary rows.
                guard case .detached(let state) = stored, state.slot.page.novelID == novelID else { continue }
                // Under-prune rather than reject a person referenced by a
                // candidate state whose effective projection hasn't landed.
                switch state.value {
                case .human(.person(let id)), .candidate(_, .person(let id), false): result.insert(id)
                default: break
                }
            }
            return result
        }
    }
}

#if targetEnvironment(simulator)
extension AIAnalysisRealmStore {
    /// A bounded transport projection of current phases, never an operation
    /// log or a second source of populated assignment values.
    struct IsolatedAuthoredPhaseReceiver {
        typealias Flow = IsolatedCurrentPhase
        typealias Assignment = AIReviewCloudBoundary.CurrentAssignment
        typealias Head = IsolatedBodyRetirement.Head

        enum Decision: String, Codable { case pending, confirmed, rejected }
        struct Dialogue: Codable {
            enum Result: String, Codable { case zero, assignments }
            let attempt: UUID
            let result: Result
            let proposals: [Assignment.State]
            let replacingRejected: UUID?

            func bytes(head: Head) throws -> Data {
                guard proposals.count <= 256, replacingRejected != attempt,
                      (result == .zero) == proposals.isEmpty,
                      Set(proposals.map { $0.slot.key }).count == proposals.count
                else { throw Flow.Failure.scope }
                var proposalIDs = Set<UUID>()
                for item in proposals {
                    guard item.valid, item.slot.page == head.page, item.generation == head.token,
                          case .candidate(let proposalID, .person(let personID), false) = item.value,
                          UUID(uuidString: personID)?.uuidString == personID,
                          proposalIDs.insert(proposalID).inserted else { throw Flow.Failure.scope }
                }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                return try encoder.encode(Dialogue(attempt: attempt, result: result,
                    proposals: proposals.sorted { $0.slot.key < $1.slot.key }, replacingRejected: replacingRejected))
            }
        }

        struct Envelope: Codable {
            let version: Int
            let head: Head
            let people: Data?
            let peopleDecision: Decision?
            let dialogue: Data?
            let dialogueDecision: Decision?
            static let limit = 256 * 1024

            func encoded() throws -> Data {
                guard version == 1, head.version > 0, head.page.valid,
                      people != nil || dialogue != nil, (people != nil) == (peopleDecision != nil),
                      (dialogue != nil) == (dialogueDecision != nil)
                else { throw Flow.Failure.scope }
                if let people {
                    let phase = try Flow.Envelope.decode(people)
                    guard phase.head == head, phase.phase == .people else { throw Flow.Failure.scope }
                }
                if let dialogue {
                    guard dialogue.count <= Flow.Envelope.limit,
                          try JSONDecoder().decode(Dialogue.self, from: dialogue).bytes(head: head) == dialogue
                    else { throw Flow.Failure.scope }
                }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(self)
                guard data.count <= Self.limit else { throw Flow.Failure.scope }
                return data
            }

            static func decode(_ data: Data) throws -> Self {
                guard data.count <= limit else { throw Flow.Failure.scope }
                let value = try JSONDecoder().decode(Self.self, from: data)
                guard try value.encoded() == data else { throw Flow.Failure.scope }
                return value
            }
        }

        /// Receipt metadata identifies the reviewed slots and exact original
        /// proposal, but does not retain the old person/speaker value.
        struct Member: Codable, Equatable {
            let slot: Assignment.Slot
            let proposal: UUID
            let stamp: Assignment.Stamp
            let fingerprint: String

            init(slot: Assignment.Slot, proposal: UUID, stamp: Assignment.Stamp, fingerprint: String) {
                self.slot = slot; self.proposal = proposal; self.stamp = stamp; self.fingerprint = fingerprint
            }

            init(proposal state: Assignment.State) throws {
                guard case .candidate(let proposal, let speaker, false) = state.value else { throw Flow.Failure.scope }
                slot = state.slot; self.proposal = proposal; stamp = state.stamp; fingerprint = speaker.digest
            }

            var valid: Bool {
                slot.valid && stamp.valid && fingerprint.utf8.count == 64 &&
                    fingerprint.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }

            func matches(_ state: Assignment.State, decision: Decision) -> Bool {
                guard state.valid, state.slot == slot else { return false }
                switch state.value {
                case .candidate(let id, let speaker, false):
                    return decision == .pending && id == proposal && state.stamp == stamp && speaker.digest == fingerprint
                case .rejection(let id, let hash):
                    return id == proposal && state.stamp == stamp && hash == fingerprint
                case .human, .humanClear:
                    return state.stamp.revision > stamp.revision
                default: return false
                }
            }
        }

        struct CurrentDialogueCohort: Codable {
            let version: Int
            let head: Head
            let attempt: UUID
            let replacingRejected: UUID?
            let result: Dialogue.Result
            let decision: Decision
            let receiptMembers: [Member]
            let currentSlots: [Assignment.State]
            static let limit = 256 * 1024

            static func canonicalMembers(_ members: [Member], head: Head) throws -> [Member] {
                guard members.count <= 256, Set(members.map { $0.slot.key }).count == members.count,
                      Set(members.map(\.proposal)).count == members.count,
                      members.allSatisfy({ $0.valid && $0.slot.page == head.page }) else { throw Flow.Failure.scope }
                return members.sorted { $0.slot.key < $1.slot.key }
            }

            func encoded() throws -> Data {
                guard version == 2, head.page.valid, head.version > 0, replacingRejected != attempt,
                      (result == .zero) == receiptMembers.isEmpty, currentSlots.count == receiptMembers.count
                else { throw Flow.Failure.scope }
                let members = try Self.canonicalMembers(receiptMembers, head: head)
                let states = currentSlots.sorted { $0.slot.key < $1.slot.key }
                guard zip(members, states).allSatisfy({ $0.1.generation == head.token && $0.0.matches($0.1, decision: decision) })
                else { throw Flow.Failure.scope }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                let bytes = try encoder.encode(Self(version: version, head: head, attempt: attempt, replacingRejected: replacingRejected,
                    result: result, decision: decision, receiptMembers: members, currentSlots: states))
                guard bytes.count <= Self.limit else { throw Flow.Failure.scope }
                return bytes
            }

            static func decode(_ data: Data) throws -> Self {
                guard data.count <= limit else { throw Flow.Failure.scope }
                let value = try JSONDecoder().decode(Self.self, from: data)
                guard try value.encoded() == data else { throw Flow.Failure.scope }
                return value
            }
        }

        /// This path covers explicit edits to an already-confirmed, owned birth.
        /// The phase receipt proves identity, not the person's current fields.
        /// Existing ordinary rows are the only value store; token+digest are CAS metadata.
        struct CurrentPersonEdit: Codable {
            struct Fields: Codable, Equatable {
                let name: String
                let aliases: [String]
                let speakerID: String
            }
            let version: Int
            let head: Head
            let birthAttempt: UUID
            let personID: UUID
            let priorToken: UUID?
            let priorDigest: String
            let token: UUID
            let fields: Fields

            func bytes() throws -> Data {
                guard version == 3, head.page.valid, head.version > 0, priorToken != token,
                      priorDigest.utf8.count == 64, priorDigest.utf8.allSatisfy({
                        (48...57).contains($0) || (97...102).contains($0)
                      }), fields.speakerID.utf8.count <= 256,
                      try CharacterAliases.name(fields.name) == fields.name,
                      try CharacterAliases.normalized(fields.aliases, canonical: fields.name) == fields.aliases
                else { throw Flow.Failure.scope }
                let data = try IsolatedAuthoredPhaseReceiver.canonical(self)
                guard data.count <= 16 * 1024 else { throw Flow.Failure.scope }
                return data
            }
        }

        private struct PersonVersion: Codable {
            let token: UUID
            let priorToken: UUID?
            let priorDigest: String
            let fieldsDigest: String
            let deliveryDigest: String
        }

        private static func canonical<T: Encodable>(_ value: T) throws -> Data {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(value)
        }

        private func confirmedPerson(_ id: UUID, attempt: UUID, head: Head) throws -> RealmManualDialoguePerson {
            _ = try activeContext(head)
            let receiptID = key(head, .people)
            guard let receipt = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: receiptID),
                  receipt.runID == attempt.uuidString, receipt.disposition == Decision.confirmed.rawValue,
                  try IsolatedBodyRetirement.owns(realm: realm, key: receiptID, head: head),
                  try ids(receipt.personIDsJSON).contains(id.uuidString)
            else { throw Flow.Failure.stale }
            guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id.uuidString)
            else { throw Flow.Failure.missingReference(id) }
            guard person.novelID == head.page.novelID, !person.isDeleted, person.aiReviewState.isEmpty,
                  person.aiReviewOrigin == receiptID + ":" + attempt.uuidString else { throw Flow.Failure.collision }
            return person
        }

        private func personFields(_ person: RealmManualDialoguePerson) throws -> CurrentPersonEdit.Fields {
            .init(name: person.name, aliases: try CharacterAliases.decode(person.aliasesJSON, canonical: person.name),
                  speakerID: person.speakerID)
        }

        private func personVersion(_ id: UUID) throws -> PersonVersion? {
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: "person-current-v1:" + id.uuidString)
            else { return nil }
            guard row.payload.count <= 512 else { throw Flow.Failure.collision }
            return try JSONDecoder().decode(PersonVersion.self, from: row.payload)
        }

        // Exact isolated producer: mutate canonical fields and record the CAS fingerprint atomically.
        // Ordinary untracked edits are not promoted into authenticated packets.
        func editConfirmedPerson(head: Head, attempt: UUID, id: UUID, fields: CurrentPersonEdit.Fields) throws -> Data {
            try Task.checkCancellation()
            return try realm.write {
                let person = try confirmedPerson(id, attempt: attempt, head: head)
                let prior = try personVersion(id)
                let baseline = Self.digest(try Self.canonical(personFields(person)))
                let edit = CurrentPersonEdit(version: 3, head: head, birthAttempt: attempt, personID: id,
                    priorToken: prior?.token, priorDigest: baseline, token: UUID(), fields: fields)
                let bytes = try edit.bytes()
                try applyPersonInsideWrite(edit, data: bytes)
                return bytes
            }
        }

        /// Rebuild only the latest delivery from the committed canonical row
        /// plus its version metadata. A restart needs no saved payload/history.
        func outboundCurrentPerson(head: Head, attempt: UUID, id: UUID) throws -> Data {
            guard !realm.isInWriteTransaction else { throw Flow.Failure.scope }
            try Task.checkCancellation()
            return try realm.write {
                let person = try confirmedPerson(id, attempt: attempt, head: head)
                guard let current = try personVersion(id) else { throw Flow.Failure.stale }
                let fields = try personFields(person)
                guard current.fieldsDigest == Self.digest(try Self.canonical(fields)) else { throw Flow.Failure.stale }
                let bytes = try CurrentPersonEdit(version: 3, head: head, birthAttempt: attempt, personID: id,
                    priorToken: current.priorToken, priorDigest: current.priorDigest, token: current.token, fields: fields).bytes()
                guard current.deliveryDigest == Self.digest(bytes) else { throw Flow.Failure.collision }
                return bytes
            }
        }

        private func applyPersonInsideWrite(_ edit: CurrentPersonEdit, data: Data) throws {
            let person = try confirmedPerson(edit.personID, attempt: edit.birthAttempt, head: edit.head)
            let prior = try personVersion(edit.personID)
            let baseline = Self.digest(try Self.canonical(personFields(person)))
            if prior?.token == edit.token {
                // Only exact delivered bytes can be acknowledged as a replay; never rewrite the row.
                guard prior?.deliveryDigest == Self.digest(data) else { throw Flow.Failure.collision }
                return
            }
            guard prior?.token == edit.priorToken, prior?.fieldsDigest == nil || prior?.fieldsDigest == baseline,
                  edit.priorDigest == baseline else { throw Flow.Failure.stale }
            let speakerID = edit.fields.speakerID
            if !speakerID.isEmpty {
                guard let voice = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: speakerID),
                      !voice.isDeleted else { throw Flow.Failure.collision }
            }
            try CharacterAliases.update(realm: realm, id: person.id, expectedName: person.name,
                expectedAliases: person.aliasesJSON, name: edit.fields.name, aliases: edit.fields.aliases)
            person.speakerID = speakerID
            let row = AIReviewBodyAuthorityRecord()
            row.id = "person-current-v1:" + edit.personID.uuidString
            row.payload = try Self.canonical(PersonVersion(token: edit.token, priorToken: edit.priorToken, priorDigest: edit.priorDigest,
                fieldsDigest: Self.digest(try Self.canonical(personFields(person))), deliveryDigest: Self.digest(data)))
            realm.add(row, update: .modified)
        }

        let realm: Realm
        init(realm: Realm) throws {
            guard IsolatedCurrentStateFixture.permits(realm),
                  realm.configuration.inMemoryIdentifier == nil,
                  realm.configuration.fileURL?.deletingLastPathComponent().lastPathComponent.hasPrefix("ai-current-state-") == true else { throw Flow.Failure.scope }
            self.realm = realm
        }

        func outboundCurrentDialogue(head: Head) throws -> Data {
            guard !realm.isInWriteTransaction else { throw Flow.Failure.scope }
            try Task.checkCancellation()
            return try realm.write {
                let managed = try activeContext(head)
                let id = key(head, .dialogue)
                guard let row = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id),
                      currentReceipt(realm: realm, receipt: row),
                      let attempt = UUID(uuidString: row.runID), let decision = Decision(rawValue: row.disposition)
                else { throw Flow.Failure.stale }
                guard let members = try IsolatedBodyRetirement.slotMembers(realm: realm, key: row.id, head: head)
                else { throw Flow.Failure.stale }
                let states = try members.map { member in
                    guard let state = try managed.store.getInsideWrite(member.slot, head: head) else { throw Flow.Failure.stale }
                    return state
                }
                try Task.checkCancellation()
                return try CurrentDialogueCohort(version: 2, head: head, attempt: attempt,
                    replacingRejected: IsolatedBodyRetirement.replaces(realm: realm, key: row.id, head: head),
                    result: members.isEmpty ? .zero : .assignments, decision: decision, receiptMembers: members, currentSlots: states).encoded()
            }
        }

        private func activeContext(_ head: Head) throws -> IsolatedAuthoredEnrollment.AIContext {
            let page = head.page
            let snapshot = try AIAnalysisRealmStore.snapshot(realm: realm, novelID: page.novelID, chapter: page.chapter)
            guard snapshot.hash == page.contentHash,
                  let managed = try IsolatedAuthoredEnrollment.aiContext(realm, snapshot: snapshot, rule: page.ruleIdentity),
                  managed.head == head else { throw Flow.Failure.stale }
            try IsolatedBodyRetirement.fence(realm: realm, page: page, offered: head)
            return managed
        }

        /// Read only committed ordinary values under one exact authority
        /// transaction. A receipt digest proves that no local edit is being
        /// relabeled as the historical AI result.
        func outbound(head: Head, includePeople: Bool, includeDialogue: Bool) throws -> Data {
            guard !realm.isInWriteTransaction, includePeople || includeDialogue else { throw Flow.Failure.scope }
            try Task.checkCancellation()
            return try realm.write {
                let snapshot = try AIAnalysisRealmStore.snapshot(realm: realm, novelID: head.page.novelID, chapter: head.page.chapter)
                guard let managed = try IsolatedAuthoredEnrollment.aiContext(realm, snapshot: snapshot, rule: head.page.ruleIdentity),
                      managed.head == head else { throw Flow.Failure.stale }
                try IsolatedBodyRetirement.fence(realm: realm, page: head.page, offered: head)
                let people = try includePeople ? outboundPeople(head) : nil
                let dialogue = try includeDialogue ? outboundDialogue(managed) : nil
                try Task.checkCancellation()
                return try Envelope(version: 1, head: head, people: people?.0, peopleDecision: people?.1,
                    dialogue: dialogue?.0, dialogueDecision: dialogue?.1).encoded()
            }
        }

        private func sourceReceipt(_ head: Head, _ mode: AIAnalysisMode) throws -> (RealmManualDialogueAIPhaseReceipt, UUID, Decision, String) {
            let id = key(head, mode)
            guard let row = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id),
                  row.novelID == head.page.novelID, row.chapter == head.page.chapter,
                  row.contentHash == head.page.contentHash, row.ruleIdentity == head.page.ruleIdentity,
                  row.phase == mode.rawValue, let attempt = UUID(uuidString: row.runID),
                  let decision = Decision(rawValue: row.disposition),
                  let digest = IsolatedBodyRetirement.envelopeDigest(realm: realm, key: id, head: head)
            else { throw Flow.Failure.stale }
            return (row, attempt, decision, digest)
        }

        private func outboundPeople(_ head: Head) throws -> (Data, Decision) {
            let (row, attempt, decision, fingerprint) = try sourceReceipt(head, .people)
            let members = try ids(row.personIDsJSON)
            guard members.count <= 256, try ids(row.assignmentIDsJSON).isEmpty else { throw Flow.Failure.collision }
            var births: [Flow.Birth] = [], references: [UUID] = []
            for id in members {
                guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { throw Flow.Failure.collision }
                guard let p = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)
                else { throw Flow.Failure.missingReference(uuid) }
                guard p.novelID == head.page.novelID, !p.isDeleted else { throw Flow.Failure.collision }
                if p.aiReviewOrigin == row.id + ":" + attempt.uuidString {
                    guard p.speakerID.isEmpty,
                          p.aiReviewState != rejectedState || decision == .rejected else { throw Flow.Failure.collision }
                    let avatar = ManualDialogueAvatarStyle.decode(p.avatarStyleJSON)
                    guard p.avatarStyleJSON.isEmpty || avatar != nil else { throw Flow.Failure.collision }
                    births.append(.init(id: uuid, name: p.name, aliases: try CharacterAliases.decode(p.aliasesJSON, canonical: p.name), avatar: avatar))
                } else {
                    guard p.aiReviewState != rejectedState else { throw Flow.Failure.collision }
                    references.append(uuid)
                }
            }
            let data = try Flow.Envelope(version: 1, head: head, phase: .people, attempt: attempt,
                result: members.isEmpty ? .zero : .people, births: births, references: references,
                replacingRejected: IsolatedBodyRetirement.replaces(realm: realm, key: row.id, head: head)).encoded()
            guard Self.digest(data) == fingerprint else { throw Flow.Failure.collision }
            return (data, decision)
        }

        private func outboundDialogue(_ managed: IsolatedAuthoredEnrollment.AIContext) throws -> (Data, Decision) {
            let head = managed.head
            let (row, attempt, decision, fingerprint) = try sourceReceipt(head, .dialogue)
            let members = try ids(row.assignmentIDsJSON)
            guard members.count <= 256, row.projectedAssignmentOwnersJSON.utf8.count <= 32 * 1024,
                  decision == .pending || members.isEmpty else { throw Flow.Failure.stale }
            let owners = try JSONDecoder().decode([String:String].self, from: Data(row.projectedAssignmentOwnersJSON.utf8))
            guard Set(owners.keys) == Set(members) else { throw Flow.Failure.collision }
            var states: [Assignment.State] = [], referenced = Set<String>()
            for member in members {
                guard let row = realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: member),
                      row.novelID == head.page.novelID, row.chapterNumber == head.page.chapter,
                      row.contentHash == head.page.contentHash, !row.isDeleted, row.aiReviewState == pendingState,
                      let proposal = owners[member].flatMap(UUID.init(uuidString:))
                else { throw Flow.Failure.collision }
                let slot = Assignment.Slot(page: head.page, location: row.location, length: row.length)
                guard let state = try managed.store.getInsideWrite(slot, head: head),
                      case .candidate(let id, .person(let speaker), false) = state.value,
                      id == proposal, try managed.store.rowIDInsideWrite(slot, head: head) == member
                else { throw Flow.Failure.collision }
                states.append(state); referenced.insert(speaker)
            }
            guard Set(try ids(row.personIDsJSON)) == referenced else { throw Flow.Failure.collision }
            let data = try Dialogue(attempt: attempt, result: states.isEmpty ? .zero : .assignments,
                proposals: states, replacingRejected: IsolatedBodyRetirement.replaces(realm: realm, key: row.id, head: head)).bytes(head: head)
            guard Self.digest(data) == fingerprint else { throw Flow.Failure.collision }
            return (data, decision)
        }

        /// The injected transport's ACK/cursor follows a successful local
        /// commit only. Failure/deferral leaves the exact delivery pending.
        func receive(_ fetch: () throws -> Data, acknowledge: (String) throws -> Void) throws {
            try Task.checkCancellation()
            let data = try fetch()
            try Task.checkCancellation()
            guard data.count <= Envelope.limit else { throw Flow.Failure.scope }
            struct Header: Decodable { let version: Int }
            switch try JSONDecoder().decode(Header.self, from: data).version {
            case 1: try apply(Envelope.decode(data))
            case 2: try applyCurrentDialogue(CurrentDialogueCohort.decode(data))
            case 3:
                let edit = try JSONDecoder().decode(CurrentPersonEdit.self, from: data)
                guard try edit.bytes() == data else { throw Flow.Failure.scope }
                try realm.write { try applyPersonInsideWrite(edit, data: data) }
            default: throw Flow.Failure.scope
            }
            try Task.checkCancellation()
            try acknowledge(Self.digest(data))
        }

        static func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        private func applyCurrentDialogue(_ value: CurrentDialogueCohort) throws {
            let head = value.head, page = head.page, id = key(head, .dialogue)
            try realm.write {
                let managed = try activeContext(head)
                let prior = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id)
                let owned = try IsolatedBodyRetirement.owns(realm: realm, key: id, head: head)
                let members = try CurrentDialogueCohort.canonicalMembers(value.receiptMembers, head: head)
                var decision = value.decision
                if let prior, owned {
                    if prior.runID == value.attempt.uuidString {
                        guard try IsolatedBodyRetirement.slotMembers(realm: realm, key: id, head: head) == members,
                              IsolatedBodyRetirement.replaces(realm: realm, key: id, head: head) == value.replacingRejected,
                              let before = Decision(rawValue: prior.disposition) else { throw Flow.Failure.collision }
                        if before != .pending {
                            guard value.decision == .pending || before == value.decision else { throw Flow.Failure.collision }
                            decision = before
                        }
                    } else {
                        guard prior.disposition == rejectedState, prior.runID == value.replacingRejected?.uuidString
                        else { throw Flow.Failure.stale }
                    }
                } else {
                    guard value.replacingRejected == nil, prior?.runID != value.attempt.uuidString else { throw Flow.Failure.stale }
                }

                var people = Set<String>(), ownedRows: [String: String] = [:]
                for (member, offered) in zip(members, value.currentSlots) {
                    if case .candidate(_, .person(let id), false) = offered.value {
                        // A late pending cohort cannot recreate even a
                        // locally missing slot after this receipt settled.
                        if decision != .pending { continue }
                        try requirePerson(id, novel: page.novelID)
                    }
                    if case .human(.person(let id)) = offered.value {
                        try requirePerson(id, novel: page.novelID)
                    }
                    let selected = try managed.store.mergeInsideWrite(offered, head: head)
                    switch selected.value {
                    case .candidate(let proposal, .person(let person), false) where proposal == member.proposal:
                        if decision == .pending {
                            people.insert(person)
                            ownedRows[try managed.store.rowIDInsideWrite(member.slot, head: head)] = proposal.uuidString
                        }
                    default: break
                    }
                }
                let receipt = RealmManualDialogueAIPhaseReceipt()
                receipt.id = id; receipt.novelID = page.novelID; receipt.chapter = page.chapter; receipt.contentHash = page.contentHash
                receipt.ruleIdentity = page.ruleIdentity; receipt.phase = AIAnalysisMode.dialogue.rawValue
                receipt.runID = value.attempt.uuidString; receipt.disposition = decision.rawValue
                receipt.personIDsJSON = try ids(people); receipt.assignmentIDsJSON = try ids(ownedRows.keys)
                receipt.projectedAssignmentOwnersJSON = String(decoding: try JSONEncoder().encode(ownedRows), as: UTF8.self)
                realm.add(receipt, update: .modified)
                try IsolatedBodyRetirement.claimSlotMembers(realm: realm, key: id, head: head,
                    envelopeDigest: IsolatedBodyRetirement.envelopeDigest(realm: realm, key: id, head: head),
                    replacingRejected: value.replacingRejected, members: members)
            }
        }

        private func requirePerson(_ id: String, novel: String) throws {
            if IsolatedCurrentPersonMerge.isSelected(realm,novel:novel),
               (try? IsolatedCurrentPersonMerge.effectiveID(realm,novel:novel,id:id)) != nil {return}
            guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { throw Flow.Failure.scope }
            guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id)
            else { throw Flow.Failure.missingReference(uuid) }
            guard person.novelID == novel, !person.isDeleted, person.aiReviewState != rejectedState
            else { throw Flow.Failure.collision }
        }

        private func apply(_ value: Envelope) throws {
            let head = value.head, page = head.page
            try realm.write {
                let snapshot = try AIAnalysisRealmStore.snapshot(realm: realm, novelID: page.novelID, chapter: page.chapter)
                guard snapshot.hash == page.contentHash,
                      let managed = try IsolatedAuthoredEnrollment.aiContext(realm, snapshot: snapshot, rule: page.ruleIdentity),
                      managed.head == head else { throw Flow.Failure.stale }
                try IsolatedBodyRetirement.fence(realm: realm, page: page, offered: head)
                if let people = value.people {
                    let flow = try Flow(realm: realm)
                    try flow.materializeInsideWrite(people)
                }
                if let dialogue = value.dialogue {
                    let payload = try JSONDecoder().decode(Dialogue.self, from: dialogue)
                    try applyDialogue(payload, digest: Self.digest(dialogue), managed: managed)
                    if let disposition = value.dialogueDecision {
                        try settle(.dialogue, attempt: payload.attempt, decision: disposition, head: head)
                    }
                }
                if let people = value.people, let disposition = value.peopleDecision {
                    try settle(.people, attempt: Flow.Envelope.decode(people).attempt, decision: disposition, head: head)
                }
            }
        }

        private func key(_ head: Head, _ mode: AIAnalysisMode) -> String {
            pendingPhaseID(novelID: head.page.novelID, chapter: head.page.chapter,
                contentHash: head.page.contentHash, rule: head.page.ruleIdentity, mode: mode)
        }

        private func applyDialogue(_ value: Dialogue, digest: String, managed: IsolatedAuthoredEnrollment.AIContext) throws {
            let head = managed.head, page = head.page, id = key(head, .dialogue)
            let stored = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id)
            let owned = try IsolatedBodyRetirement.owns(realm: realm, key: id, head: head)
            guard owned || stored?.runID != value.attempt.uuidString else { throw Flow.Failure.stale }
            if let stored, owned {
                if stored.runID == value.attempt.uuidString {
                    guard IsolatedBodyRetirement.envelopeDigest(realm: realm, key: id, head: head) == digest else {
                        throw Flow.Failure.collision
                    }
                    return
                }
                guard stored.disposition == AIAnalysisRealmStore.rejectedState,
                      stored.runID == value.replacingRejected?.uuidString else { throw Flow.Failure.stale }
            } else if value.replacingRejected != nil { throw Flow.Failure.stale }

            let receipt = RealmManualDialogueAIPhaseReceipt()
            receipt.id = id; receipt.novelID = page.novelID; receipt.chapter = page.chapter
            receipt.contentHash = page.contentHash; receipt.ruleIdentity = page.ruleIdentity
            receipt.phase = AIAnalysisMode.dialogue.rawValue; receipt.runID = value.attempt.uuidString
            var references = Set<String>(), assignments: [String: String] = [:]
            for proposed in value.proposals {
                guard case .candidate(let proposalID, .person(let personID), false) = proposed.value,
                      let uuid = UUID(uuidString: personID) else { throw Flow.Failure.scope }
                guard let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: personID)
                else { throw Flow.Failure.missingReference(uuid) }
                guard person.novelID == page.novelID, !person.isDeleted, person.aiReviewState != rejectedState
                else { throw Flow.Failure.collision }
                references.insert(personID)
                if try managed.store.getInsideWrite(proposed.slot, head: head)?.value.isHuman == true { continue }
                let accepted = try managed.store.mergeInsideWrite(proposed, head: head)
                if accepted == proposed {
                    assignments[try managed.store.rowIDInsideWrite(proposed.slot, head: head)] = proposalID.uuidString
                }
            }
            receipt.personIDsJSON = try ids(references)
            receipt.assignmentIDsJSON = try ids(assignments.keys)
            receipt.projectedAssignmentOwnersJSON = String(decoding: try JSONEncoder().encode(assignments), as: UTF8.self)
            realm.add(receipt, update: .modified)
            try IsolatedBodyRetirement.claimSlotMembers(realm: realm, key: id, head: head,
                envelopeDigest: digest, replacingRejected: value.replacingRejected,
                members: value.proposals.map(Member.init(proposal:)))
        }

        private func settle(_ mode: AIAnalysisMode, attempt: UUID, decision: Decision, head: Head) throws {
            let id = key(head, mode)
            guard let row = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id),
                  row.runID == attempt.uuidString,
                  try IsolatedBodyRetirement.owns(realm: realm, key: id, head: head)
            else { throw Flow.Failure.stale }
            // A replay of an earlier pending snapshot never reverses a choice.
            guard decision != .pending, row.disposition != decision.rawValue else { return }
            guard row.disposition == Decision.pending.rawValue else { throw Flow.Failure.collision }
            try AIAnalysisRealmStore.settlePending(realm: realm, novelID: head.page.novelID, chapters: [head.page.chapter],
                accept: decision == .confirmed, selecting: { $0.id == id && $0.runID == attempt.uuidString })
        }
    }
}
#endif
#endif

#if DEBUG && (targetEnvironment(simulator) || IRODORI_LOCAL_AUTHORED_PREVIEW)
@objc final class AIReviewBodyAuthorityRecord: Object {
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

extension AIAnalysisRealmStore {
    /// Default-off enrollment for a clean authored page, only available to
    /// the local encrypted simulator fixture. No legacy rows are adopted.
    enum IsolatedAuthoredEnrollment {
        enum Failure: Error { case unsupported, recoveryRequired, paused }
        private struct Marker: Codable {
            let version: Int
            let writer: UUID
            let novel: String
            let chapter: Int
            var active: Bool
        }
        typealias Authority = IsolatedBodyRetirement
        typealias Assignment = AIReviewCloudBoundary.CurrentAssignment

        private static func permits(_ realm: Realm) -> Bool {
            realm.configuration.inMemoryIdentifier == nil && IsolatedCurrentStateFixture.permits(realm) &&
            realm.schema.objectSchema.contains { $0.className == AIReviewBodyAuthorityRecord.className() }
        }

        private static func key(_ novel: String, _ chapter: Int) -> String {
            "authored-managed-v1:" + AIAnalysisSnapshot.digest(String(novel.utf8.count) + ":" + novel + ":" + String(chapter))
        }

        static func hasMarker(_ realm: Realm, novel: String, chapter: Int) -> Bool {
            permits(realm) && realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(novel, chapter)) != nil
        }

        private static func marker(_ realm: Realm, novel: String, chapter: Int) throws -> Marker? {
            guard hasMarker(realm, novel: novel, chapter: chapter) else { return nil }
            guard let bytes = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(novel, chapter))?.payload,
                  bytes.count <= 512, let decoded = try? JSONDecoder().decode(Marker.self, from: bytes), decoded.version == 1,
                  decoded.novel == novel, decoded.chapter == chapter
            else { throw Failure.recoveryRequired }
            return decoded
        }

        private static func checkAuthored(_ realm: Realm, novel: String) throws {
            guard permits(realm), novel.hasPrefix("synthetic-"),
                  RealmNovel.SearchNovelWith(realm: realm, novelID: novel)?.m_type == NovelType.UserCreated.rawValue
            else { throw Failure.unsupported }
        }

        /// Stored paused markers are just as protective as active ones.
        /// A damaged marker cannot establish a safe selection, so hold.
        static func protectedNovelIDs(_ realm: Realm) throws -> Set<String> {
            guard realm.schema.objectSchema.contains(where: { $0.className == AIReviewBodyAuthorityRecord.className() }) else { return [] }
            var ids=Set<String>()
            for row in realm.objects(AIReviewBodyAuthorityRecord.self).filter("id BEGINSWITH %@", "authored-managed-v1:") {
                guard row.payload.count <= 512,
                      let value = try? JSONDecoder().decode(Marker.self, from: row.payload),
                      value.version == 1, value.chapter > 0, row.id == key(value.novel, value.chapter),
                      value.novel.hasPrefix("synthetic-")
                else { throw ManualDialogueStore.BackupGuardFailure.managed }
                ids.insert(value.novel)
            }
            return ids
        }
        static func requireNoUnportableMarker(_ realm: Realm, novels: Set<String>?) throws {
            let owned=try protectedNovelIDs(realm)
            guard novels.map({owned.isDisjoint(with:$0)}) ?? owned.isEmpty else {
                throw ManualDialogueStore.BackupGuardFailure.managed
            }
        }

        static func visibilityIsAuthorized(_ realm: Realm, novel: String, chapter: Int) -> Bool {
            (try? checkAuthored(realm, novel: novel)) != nil &&
                (try? marker(realm, novel: novel, chapter: chapter)) != nil
        }

        static func enroll(_ authority: Authority, head: Authority.Head) throws {
            let realm = authority.realm, page = head.page
            try checkAuthored(realm, novel: page.novelID)
            let apply = {
                try authority.validateWrite(head)
                guard try marker(realm, novel: page.novelID, chapter: page.chapter) == nil,
                      realm.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND novelID = %@ AND chapterNumber = %@",
                        page.novelID, page.chapter).isEmpty,
                      realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@ AND chapter = %@",
                        page.novelID, page.chapter).isEmpty,
                      realm.objects(RealmManualDialogueAIOutboundIntent.self).filter("transferred = false").isEmpty
                else { throw Failure.recoveryRequired }
                let row = AIReviewBodyAuthorityRecord(); row.id = key(page.novelID, page.chapter)
                row.payload = try JSONEncoder().encode(Marker(version: 1, writer: UUID(), novel: page.novelID, chapter: page.chapter, active: true))
                realm.add(row)
            }
            if realm.isInWriteTransaction { try apply() } else { try realm.write { try apply() } }
        }

        static func pause(_ realm: Realm, novel: String, chapter: Int) throws {
            try checkAuthored(realm, novel: novel)
            try realm.write {
                guard var current = try marker(realm, novel: novel, chapter: chapter),
                      let record = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(novel, chapter))
                else { throw Failure.unsupported }
                current.active = false
                record.payload = try JSONEncoder().encode(current)
            }
        }

        static func requireActive(_ realm: Realm, page: AIReviewCloudBoundary.PageProof) throws {
            try checkAuthored(realm, novel: page.novelID)
            guard let existing = try marker(realm, novel: page.novelID, chapter: page.chapter) else { throw Failure.unsupported }
            guard existing.active else { throw Failure.paused }
            guard realm.objects(RealmManualDialogueAIOutboundIntent.self).filter("transferred = false").isEmpty else {
                throw Failure.recoveryRequired
            }
        }

        struct AIContext {
            let head: Authority.Head
            let writer: UUID
            let store: Assignment.Store
        }

        static func aiContext(_ realm: Realm, snapshot: AIAnalysisSnapshot, rule: String) throws -> AIContext? {
            guard let marker = try marker(realm, novel: snapshot.novelID, chapter: snapshot.chapter) else {
                guard snapshot.authoredGeneration == nil else { throw Failure.recoveryRequired }
                return nil
            }
            let page = AIReviewCloudBoundary.PageProof(novelID: snapshot.novelID, chapter: snapshot.chapter,
                contentHash: snapshot.hash, ruleIdentity: rule)
            try requireActive(realm, page: page)
            let head = try Authority.enrolledCurrentHead(realm: realm, page: page)
            guard snapshot.authoredGeneration == head.token else { throw Failure.recoveryRequired }
            return .init(head: head, writer: marker.writer,
                store: try Assignment.Store(realm: realm, source: realm, projectsEffectiveRows: true))
        }

        static func editIfEnrolled(_ realm: Realm, novel: String, chapter: Int, hash: String,
                                  ranges: [NSRange], edit: () throws -> Assignment.Edit) throws -> Bool {
            guard let existing = try marker(realm, novel: novel, chapter: chapter) else {
                #if IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
                if DeveloperAuthoredProfile.hasManagedBook(realm, novel: novel) { throw Failure.recoveryRequired }
                #endif
                return false
            }
            try checkAuthored(realm, novel: novel)
            guard existing.active else { throw Failure.paused }
            guard realm.objects(RealmManualDialogueAIOutboundIntent.self).filter("transferred = false").isEmpty,
                  let rule = DialogueRuleStore.configured(realm: realm, novelID: novel)
            else { throw Failure.recoveryRequired }
            let page = AIReviewCloudBoundary.PageProof(novelID: novel, chapter: chapter, contentHash: hash, ruleIdentity: rule.rawValue)
            let head = try Authority.enrolledCurrentHead(realm: realm, page: page)
            let store = try Assignment.Store(realm: realm, source: realm, projectsEffectiveRows: true)
            let operation = try edit()
            for range in ranges {
                let slot = Assignment.Slot(page: page, location: range.location, length: range.length)
                try store.editInsideWrite(slot, operation, writer: existing.writer, head: head)
            }
            return true
        }
    }

    /// Synthetic authority only. No observer or normal restore can promote a local hash.
    struct IsolatedBodyRetirement {
        enum Failure: Error, Equatable { case unproven, stale, notIsolated }
        struct Head: Codable, Equatable {
            let page: AIReviewCloudBoundary.PageProof
            let version: UInt64
            let token: UUID
        }
        struct Transition: Codable, Equatable {
            let retired, replacement: Head
            fileprivate init(retired: Head, replacement: Head) {
                self.retired = retired; self.replacement = replacement
            }
        }
        struct Inventory: Equatable {
            let assignments, phaseReceipts, pendingPeople, candidateAssignments: [String]
        }
        private struct Stored: Codable {
            let head: Head
            let transition: Transition?
        }
        let realm: Realm
        private let id: String

        init(realm: Realm, authorizedHead: Head) throws {
            guard IsolatedCurrentStateFixture.permits(realm),
                  realm.schema.objectSchema.contains(where: { $0.className == AIReviewBodyAuthorityRecord.className() })
            else { throw Failure.notIsolated }
            guard authorizedHead.version > 0 else { throw Failure.unproven }
            self.realm = realm
            id = Self.key(authorizedHead.page)
            let attach = { [self] in
                try verify(authorizedHead.page)
                if realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: id) != nil {
                    guard try stored().head == authorizedHead else { throw Failure.stale }
                } else {
                    try persist(.init(head: authorizedHead, transition: nil))
                }
            }
            if realm.isInWriteTransaction { try attach() } else { try realm.write { try attach() } }
        }

        private static func key(_ page: AIReviewCloudBoundary.PageProof) -> String {
            let novel = page.novelID
            return AIAnalysisSnapshot.digest("page-head-v1|"+String(novel.utf8.count)+":"+novel+"|"+String(page.chapter))
        }

        static func fence(realm: Realm, page: AIReviewCloudBoundary.PageProof, offered: Head?) throws {
            let enabled = realm.schema.objectSchema.contains { $0.className == AIReviewBodyAuthorityRecord.className() }
            guard enabled else {
                guard offered == nil else { throw Failure.notIsolated }
                return
            }
            guard realm.isInWriteTransaction, let offered, offered.page == page,
                  let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(page)),
                  row.payload.count <= 8192,
                  try JSONDecoder().decode(Stored.self, from: row.payload).head == offered
            else { throw Failure.stale }
        }

        static func projectionOwner(realm: Realm, novelID: String, chapter: Int, hash: String) -> String? {
            guard IsolatedCurrentStateFixture.permits(realm),
                  realm.schema.objectSchema.contains(where: { $0.className == AIReviewBodyAuthorityRecord.className() })
            else { return nil }
            let identity = AIReviewCloudBoundary.PageProof(novelID: novelID, chapter: chapter, contentHash: hash, ruleIdentity: "")
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(identity)),
                  row.payload.count <= 8192,
                  let head = (try? JSONDecoder().decode(Stored.self, from: row.payload))?.head,
                  head.page.novelID == novelID, head.page.chapter == chapter, head.page.contentHash == hash,
                  DialogueRuleStore.configured(realm: realm, novelID: novelID)?.rawValue == head.page.ruleIdentity
            else { return nil }
            return "current-state:" + head.token.uuidString
        }

        #if targetEnvironment(simulator)
        private struct SlotOwner: Codable {
            let format: Int
            let token: UUID
            let envelopeDigest: String?
            let replacingRejected: UUID?
            let members: [IsolatedAuthoredPhaseReceiver.Member]
        }

        private static func readSlotOwner(realm: Realm, key: String) -> SlotOwner? {
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: "receipt-owner-v1:" + key),
                  row.payload.count <= IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort.limit,
                  let owner = try? JSONDecoder().decode(SlotOwner.self, from: row.payload),
                  owner.format == 2, owner.members.count <= 256 else { return nil }
            return owner
        }

        static func slotMembers(realm: Realm, key: String, head: Head) throws -> [IsolatedAuthoredPhaseReceiver.Member]? {
            guard let owner = readSlotOwner(realm: realm, key: key), owner.token == head.token else { return nil }
            return try IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort.canonicalMembers(owner.members, head: head)
        }

        static func claimSlotMembers(realm: Realm, key: String, head: Head, envelopeDigest: String?,
                                    replacingRejected: UUID?, members: [IsolatedAuthoredPhaseReceiver.Member]) throws {
            guard realm.isInWriteTransaction else { throw Failure.unproven }
            let sorted = try IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort.canonicalMembers(members, head: head)
            let row = AIReviewBodyAuthorityRecord()
            row.id = "receipt-owner-v1:" + key
            row.payload = try JSONEncoder().encode(SlotOwner(format: 2, token: head.token, envelopeDigest: envelopeDigest,
                replacingRejected: replacingRejected, members: sorted))
            guard row.payload.count <= IsolatedAuthoredPhaseReceiver.CurrentDialogueCohort.limit else { throw Failure.unproven }
            realm.add(row, update: .modified)
        }
        #endif

        private static func parsedOwner(realm: Realm, key: String) -> (UUID, String?, UUID?)? {
            #if targetEnvironment(simulator)
            if let owner = readSlotOwner(realm: realm, key: key) { return (owner.token, owner.envelopeDigest, owner.replacingRejected) }
            #endif
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: "receipt-owner-v1:" + key),
                  row.payload.count <= 138, let payload = String(data: row.payload, encoding: .utf8) else { return nil }
            let parts = payload.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count), let token = UUID(uuidString: String(parts[0])),
                  token.uuidString == parts[0] else { return nil }
            if parts.count == 1 { return (token, nil, nil) }
            let digest = parts[1]
            guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            if parts.count == 2 { return (token, String(digest), nil) }
            guard let replaced = UUID(uuidString: String(parts[2])), replaced.uuidString == parts[2] else { return nil }
            return (token, String(digest), replaced)
        }

        static func owns(realm: Realm, key: String, head: Head?) throws -> Bool {
            guard let head else { return true }
            return parsedOwner(realm: realm, key: key)?.0 == head.token
        }

        static func envelopeDigest(realm: Realm, key: String, head: Head?) -> String? {
            guard let head, let owner = parsedOwner(realm: realm, key: key), owner.0 == head.token else { return nil }
            return owner.1
        }

        static func replaces(realm: Realm, key: String, head: Head) -> UUID? {
            guard let owner = parsedOwner(realm: realm, key: key), owner.0 == head.token else { return nil }
            return owner.2
        }

        static func claim(realm: Realm, key: String, head: Head?, envelopeDigest: String? = nil, replacingRejected: UUID? = nil) {
            guard let head else { return }
            let row = AIReviewBodyAuthorityRecord(); row.id = "receipt-owner-v1:" + key
            var body = head.token.uuidString
            if let digest = envelopeDigest { body += ":" + digest; if let replacingRejected { body += ":" + replacingRejected.uuidString } }
            row.payload = Data(body.utf8)
            realm.add(row, update: .modified)
        }

        static func enrolledCurrentHead(realm: Realm, page: AIReviewCloudBoundary.PageProof) throws -> Head {
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: key(page)),
                  row.payload.count <= 8192 else { throw Failure.unproven }
            let head = try JSONDecoder().decode(Stored.self, from: row.payload).head
            guard head.page == page else { throw Failure.stale }
            return head
        }

        private func stored() throws -> Stored {
            guard let row = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: id),
                  row.payload.count <= 8192 else { throw Failure.unproven }
            return try JSONDecoder().decode(Stored.self, from: row.payload)
        }

        private func persist(_ value: Stored) throws {
            let row = AIReviewBodyAuthorityRecord()
            row.id = id; row.payload = try JSONEncoder().encode(value)
            realm.add(row, update: .modified)
        }

        private func verify(_ page: AIReviewCloudBoundary.PageProof) throws {
            guard page.valid,
                  let rule = DialogueRuleStore.configured(realm: realm, novelID: page.novelID), rule.rawValue == page.ruleIdentity,
                  let story = DialogueRuleStore.persistedStory(realm: realm, novelID: page.novelID, chapter: page.chapter),
                  ManualDialogueDetector.hash(story.content) == page.contentHash
            else { throw Failure.unproven }
        }

        /// Accept only a caller-authorized replacement after the actual body
        /// write; the exact previous head is the compare-and-set predicate.
        func recordExplicitReplacement(expected: Head, replacement: AIReviewCloudBoundary.PageProof) throws -> Transition {
            try realm.write {
                guard try stored().head == expected, expected.version < UInt64.max else { throw Failure.stale }
                guard expected.page.novelID == replacement.novelID, expected.page.chapter == replacement.chapter,
                      expected.page.ruleIdentity == replacement.ruleIdentity,
                      expected.page.contentHash != replacement.contentHash else { throw Failure.unproven }
                try verify(replacement)
                let next = Head(page: replacement, version: expected.version + 1, token: UUID())
                let transition = Transition(retired: expected, replacement: next)
                try persist(.init(head: next, transition: transition))
                return transition
            }
        }

        struct LocalBodyWitness {
            fileprivate let head: Head
            fileprivate let url: URL
            fileprivate let digest: SHA256.Digest
            fileprivate let file: URL?
            fileprivate let memoryID: String?
        }

        func captureReceive(_ head: Head) throws -> LocalBodyWitness {
            guard IsolatedCurrentStateFixture.permits(realm), !realm.isInWriteTransaction,
                  head.page.novelID.hasPrefix("synthetic-") else { throw Failure.notIsolated }
            try validateWrite(head)
            guard let asset = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: head.page.novelID,
                                                                  chapterNumber: head.page.chapter)?.storyListAsset,
                  let bytes = asset.storedData(), bytes.count <= 16 * 1024 * 1024 else { throw Failure.unproven }
            return .init(head: head, url: asset.filePath, digest: SHA256.hash(data: bytes),
                         file: realm.configuration.fileURL, memoryID: realm.configuration.inMemoryIdentifier)
        }

        #if targetEnvironment(simulator)
        #if targetEnvironment(simulator)
        // Only a snapshot obtained by the verified managed reader can enter.
        // The caller must hold its editing/outbox gate throughout this sync
        // method; check it again inside the same Realm write before swapping.
        func receiveManagedBody(_ remote: AIReviewCloudBoundary.IsolatedCurrentAssignmentWire.VerifiedBody,
                                local: LocalBodyWitness,
                                requireQuiescent: () throws -> Void,
                                beforeCommit: (URL) throws -> Void = { _ in }) throws -> Head {
            guard local.file == realm.configuration.fileURL, local.memoryID == realm.configuration.inMemoryIdentifier,
                  local.head == remote.predecessor,
                  AIReviewCloudBoundary.IsolatedCurrentAssignmentWire.VerifiedBody.follows(local.head, remote.head)
            else { throw Failure.stale }
            return try applyManagedBody(remote, local: local, gap: false,
                requireQuiescent: requireQuiescent, beforeCommit: beforeCommit)
        }

        func receiveGapCheckpoint(_ checkpoint: AIReviewCloudBoundary.IsolatedCurrentAssignmentWire.VerifiedGapCheckpoint,
                                  local: LocalBodyWitness, requireQuiescent: () throws -> Void,
                                  beforeCommit: (URL) throws -> Void = { _ in }) throws -> Head {
            let body = checkpoint.body
            let old = local.head, new = body.head
            guard old.version > 0, new.version > old.version, new.version - old.version > 1,
                  new.page.novelID == old.page.novelID, new.page.chapter == old.page.chapter,
                  new.page.ruleIdentity == old.page.ruleIdentity, new.token != old.token,
                  body.predecessor != nil
            else { throw Failure.stale }
            return try applyManagedBody(body, local: local, gap: true,
                requireQuiescent: requireQuiescent, beforeCommit: beforeCommit)
        }

        private func applyManagedBody(_ remote: AIReviewCloudBoundary.IsolatedCurrentAssignmentWire.VerifiedBody,
                                      local: LocalBodyWitness, gap: Bool, requireQuiescent: () throws -> Void,
                                      beforeCommit: (URL) throws -> Void) throws -> Head {
            guard local.file == realm.configuration.fileURL, local.memoryID == realm.configuration.inMemoryIdentifier
            else { throw Failure.stale }
            _ = try remote.descriptor.verified(Data(remote.text.utf8), as: remote.head)
            func gate() throws {
                try requireQuiescent()
                if realm.schema.objectSchema.contains(where: { $0.className == RealmManualDialogueAIOutboundIntent.className() }),
                   !realm.objects(RealmManualDialogueAIOutboundIntent.self).filter("transferred = false").isEmpty {
                    throw Failure.stale
                }
            }
            return try saveImmutableBody(expected: local.head, content: remote.text, subtitle: nil,
                incoming: remote.head, checkpointOnly: gap, witness: local, requireQuiescent: gate, beforeCommit: beforeCommit)
        }

        #endif

        #endif

        /// Synthetic editor-save only. The legacy bulk setter overwrites a
        /// mutable external file, so it is intentionally not called here.
        func saveIsolatedEditorBody(expected: Head, content: String, subtitle: String?,
                                    requireEnrollment: Bool = false, beforeCommit: (URL) throws -> Void = { _ in }) throws -> Head {
            try saveImmutableBody(expected: expected, content: content, subtitle: subtitle,
                incoming: nil, checkpointOnly: false, witness: nil, requireQuiescent: {
                    if requireEnrollment { try IsolatedAuthoredEnrollment.requireActive(realm, page: expected.page) }
                }, beforeCommit: beforeCommit)
        }

        private func saveImmutableBody(expected: Head, content: String, subtitle: String?, incoming: Head?, checkpointOnly: Bool,
                                       witness: LocalBodyWitness?, requireQuiescent: () throws -> Void,
                                       beforeCommit: (URL) throws -> Void) throws -> Head {
            guard IsolatedCurrentStateFixture.permits(realm), !realm.isInWriteTransaction,
                  expected.page.novelID.hasPrefix("synthetic-"), expected.version < UInt64.max
            else { throw Failure.notIsolated }
            try requireQuiescent()
            try validateWrite(expected)
            let page = expected.page
            let nextHash = ManualDialogueDetector.hash(content)
            guard content.utf8.count <= 4 * 1024 * 1024 else { throw Failure.unproven }
            guard checkpointOnly || page.contentHash != nextHash else { return expected }
            guard let bulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: page.novelID, chapterNumber: page.chapter),
                  let priorAsset = bulk.storyListAsset, let priorBytes = priorAsset.storedData(),
                  priorBytes.count <= 16 * 1024 * 1024,
                  var stories = RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData: priorBytes),
                  let index = stories.firstIndex(where: { $0.novelID == page.novelID && $0.chapterNumber == page.chapter }),
                  stories.filter({ $0.novelID == page.novelID && $0.chapterNumber == page.chapter }).count == 1
            else { throw Failure.unproven }
            let bulkID = bulk.id, oldURL = priorAsset.filePath
            if let witness, witness.url != oldURL || witness.digest != SHA256.hash(data: priorBytes) { throw Failure.stale }
            stories[index].content = content
            if let subtitle, !subtitle.isEmpty { stories[index].subtitle = subtitle }
            let encoded = try JSONEncoder().encode(stories)
            guard encoded.count <= 32 * 1024 * 1024, let compressed = NiftyUtility.compress(data: encoded),
                  compressed.count <= 16 * 1024 * 1024 else { throw Failure.unproven }
            // Use the actual persisted CreamAsset path property, but not its
            // public create helper, which can silently reuse an existing file.
            guard realm.schema.objectSchema.first(where: { $0.className == CreamAsset.className() })?
                .properties.contains(where: { $0.name == "uniqueFileName" }) == true else { throw Failure.unproven }
            let staged = CreamAsset(value: ["uniqueFileName": "synthetic-state-" + UUID().uuidString + "_editor"])
            let newURL = staged.filePath
            try compressed.write(to: newURL, options: .withoutOverwriting)
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: newURL) } }
            guard staged.storedData() == compressed else { throw Failure.unproven }
            let replacement = AIReviewCloudBoundary.PageProof(novelID: page.novelID, chapter: page.chapter, contentHash: nextHash, ruleIdentity: page.ruleIdentity)
            let next = incoming ?? Head(page: replacement, version: expected.version + 1, token: UUID())
            guard next.page == replacement else { throw Failure.stale }
            try realm.write {
                try requireQuiescent()
                try validateWrite(expected)
                guard let current = realm.object(ofType: RealmStoryBulk.self, forPrimaryKey: bulkID),
                      current.storyListAsset?.filePath == oldURL,
                      current.LoadCreamAssetBinary() == priorBytes, staged.storedData() == compressed
                else { throw Failure.stale }
                current.storyListAsset = staged
                try verify(replacement)
                try persist(.init(head: next, transition: checkpointOnly ? nil : .init(retired: expected, replacement: next)))
                try beforeCommit(newURL)
            }
            committed = true
            // Only scoped invalidation, and only after commit. Both current
            // reader and same-bulk neighbor keep their normal loading paths.
            if RealmStoryBulk.storyCache?.novelID == page.novelID,
               RealmStoryBulk.storyCache?.chapterNumber == page.chapter { RealmStoryBulk.storyCache = nil }
            if RealmStoryBulk.bulkStoryArrayCacheID == bulkID {
                RealmStoryBulk.bulkStoryArrayCacheID = nil; RealmStoryBulk.bulkStoryArrayCache = nil
            }
            return next
        }

        /// A candidate caller must present the exact live generation, not
        /// obtain permission by hashing the local chapter again.
        func validateWrite(_ offered: Head) throws {
            guard try offered == stored().head else { throw Failure.stale }
            try verify(offered.page)
        }

        func inventory(_ proof: Transition) throws -> Inventory {
            try validateWrite(proof.replacement)
            guard try stored().transition == proof else { throw Failure.stale }
            let old = proof.retired.page
            let assignments = realm.objects(RealmManualDialogueAssignment.self)
                .filter("novelID = %@ AND chapterNumber = %@ AND contentHash = %@", old.novelID, old.chapter, old.contentHash)
            let assignmentIDs = Set(assignments.map(\.id))
            let all = realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@", old.novelID)
            let retired = all.filter { $0.chapter == old.chapter && $0.contentHash == old.contentHash && $0.ruleIdentity == old.ruleIdentity }
            let receiptIDs = Set(retired.map(\.id))
            let retainedPeople = Set(try all.filter { !receiptIDs.contains($0.id) && $0.disposition != rejectedState }
                .flatMap { try ids($0.personIDsJSON) })
            var candidateIDs: [String] = []
            var candidateReferences = Set<String>()
            if realm.schema.objectSchema.contains(where: { $0.className == AIReviewCurrentAssignmentRecord.className() }) {
                for row in realm.objects(AIReviewCurrentAssignmentRecord.self) {
                    guard row.payload.count <= 8192 else { throw Failure.unproven }
                    let stored = try AIReviewCloudBoundary.CurrentAssignment.StoredAssignment(row)
                    let page = stored.slot.page
                    guard page.novelID == old.novelID else { continue }
                    if page == old { candidateIDs.append(row.id); continue }
                    guard case .detached(let state) = stored else { continue }
                    switch state.value {
                    case .human(.person(let id)), .candidate(_, .person(let id), false): candidateReferences.insert(id)
                    default: break
                    }
                }
            }
            var births = Set<String>()
            for receipt in retired {
                for id in try ids(receipt.personIDsJSON) {
                    guard !retainedPeople.contains(id), !candidateReferences.contains(id),
                          let p = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: id),
                          p.novelID == old.novelID, !p.isDeleted, p.aiReviewState == pendingState,
                          p.aiReviewOrigin == receipt.id || p.aiReviewOrigin == receipt.id + ":" + receipt.runID,
                          !realm.objects(RealmManualDialogueAssignment.self).filter(
                            "novelID = %@ AND personID = %@ AND isDeleted = false AND aiReviewState != %@", old.novelID, id, rejectedState
                          ).contains(where: { !assignmentIDs.contains($0.id) })
                    else { continue }
                    births.insert(id)
                }
            }
            return .init(assignments: assignmentIDs.sorted(), phaseReceipts: receiptIDs.sorted(), pendingPeople: births.sorted(), candidateAssignments: candidateIDs.sorted())
        }

        func withAuthorizedWrite(_ accepted: Head, _ action: () throws -> Void) throws {
            try realm.write {
                try validateWrite(accepted)
                try action()
                try validateWrite(accepted)
            }
        }

        /// Only the captured assignment and receipt rows are removed. Pending
        /// births are still inventory-only until all assignment references use
        /// this same authority; confirmed/manual people are always retained.
        func clean(_ proof: Transition, approved: Inventory) throws {
            try realm.write {
                guard try inventory(proof) == approved else { throw Failure.stale }
                for id in approved.assignments {
                    guard let row = realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: id) else { throw Failure.stale }
                    realm.delete(row)
                }
                for id in approved.candidateAssignments {
                    guard let row = realm.object(ofType: AIReviewCurrentAssignmentRecord.self, forPrimaryKey: id) else { throw Failure.stale }
                    realm.delete(row)
                }
                for id in approved.phaseReceipts {
                    guard let row = realm.object(ofType: RealmManualDialogueAIPhaseReceipt.self, forPrimaryKey: id) else { throw Failure.stale }
                    realm.delete(row)
                    if let owner = realm.object(ofType: AIReviewBodyAuthorityRecord.self, forPrimaryKey: "receipt-owner-v1:" + id) {
                        realm.delete(owner)
                    }
                }
            }
        }
    }
}
#endif
