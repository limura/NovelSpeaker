import Foundation
import RealmSwift
#if DEBUG && targetEnvironment(simulator)
import CloudKit
#endif

enum AIAnalysisRealmStore {
    static let pendingState = "pending"
    static let rejectedState = "rejected"

    struct AliasReviewEntry: Codable, Equatable {
        let suggestion:AIAliasSuggestion, chapter:Int, hash:String, targetName:String, targetAliases:[String]

        func verifies(in snapshot:AIAnalysisSnapshot)->Bool {
            guard snapshot.chapter==chapter,snapshot.hash==hash,
                  snapshot.content.range(of:suggestion.evidence,options:.literal) != nil,
                  let target=snapshot.people.first(where:{$0.id==suggestion.personID}),
                  target.name==targetName,target.aliases==targetAliases else{return false}
            return !AIPersonMatching.exact(suggestion.name,in:snapshot.people).contains(where:{$0.id==target.id})
        }
    }
    static func aliasReviews(realm:Realm,novelID:String)->[AliasReviewEntry] {
        guard realm.schema.objectSchema.contains(where:{$0.className==RealmManualDialogueAliasReview.className()}),
              let data=realm.object(ofType:RealmManualDialogueAliasReview.self,forPrimaryKey:novelID)?.payload,
              data.count<=512_000,let entries=try? JSONDecoder().decode([AliasReviewEntry].self,from:data),
              entries.count<=80 else{return []}
        return entries
    }
    static func saveAliasReviews(realm:Realm,novelID:String,snapshot:AIAnalysisSnapshot,suggestions:[AIAliasSuggestion])throws {
        guard !suggestions.isEmpty else{return}
        guard realm.isInWriteTransaction,snapshot.novelID==novelID,
              realm.schema.objectSchema.contains(where:{$0.className==RealmManualDialogueAliasReview.className()}) else{throw AIAnalysisError.stale}
        var entries=aliasReviews(realm:realm,novelID:novelID)
        for item in suggestions {
            guard let target=snapshot.people.first(where:{$0.id==item.personID}),target.name==item.targetName,target.aliases==item.targetAliases else{continue}
            let entry=AliasReviewEntry(suggestion:item,chapter:snapshot.chapter,hash:snapshot.hash,targetName:target.name,targetAliases:target.aliases)
            guard entry.verifies(in:snapshot) else{continue}
            entries.removeAll{$0.chapter==entry.chapter && $0.suggestion.personID==item.personID && $0.suggestion.name==item.name}
            entries.insert(entry,at:0)
        }
        try writeAliasReviews(realm:realm,novelID:novelID,entries:Array(entries.prefix(80)))
    }
    static func writeAliasReviews(realm:Realm,novelID:String,entries:[AliasReviewEntry])throws {
        guard realm.isInWriteTransaction else{throw AIAnalysisError.stale}
        var kept=entries
        var data=try JSONEncoder().encode(kept)
        while data.count>512_000,!kept.isEmpty {
            kept.removeLast()
            data=try JSONEncoder().encode(kept)
        }
        let row=realm.object(ofType:RealmManualDialogueAliasReview.self,forPrimaryKey:novelID) ?? RealmManualDialogueAliasReview()
        if kept.isEmpty { if row.realm != nil {realm.delete(row)};return }
        if row.realm==nil {row.novelID=novelID;realm.add(row)}
        row.payload=data
    }

    static func batchRule(realm:Realm,novelID:String,allowUnconfigured:Bool=false)throws->String {
        if let rule=DialogueRuleStore.configured(realm:realm,novelID:novelID){return rule.rawValue}
        if allowUnconfigured{return DialogueRuleStore.effective(realm:realm,novelID:novelID).rawValue}
        throw AIAnalysisError.stale
    }
    static func beginDirectRun(realm: Realm, draft: AIBatchDraft) throws {
        guard realm.isInWriteTransaction, let run = draft.directRunID,
              UUID(uuidString: run) != nil, draft.pages.count == 1,
              draft.pages[0].dialogue == nil, !draft.phases.extractsPeople || draft.pages[0].newPeople == nil
        else { throw AIAnalysisError.stale }
        try draft.validateStructure()
        let rule = try batchRule(realm: realm, novelID: draft.novelID, allowUnconfigured: !draft.phases.infersSpeakers)
        let source = try snapshot(realm: realm, novelID: draft.novelID, chapter: draft.first)
        guard rule == draft.ruleIdentity, source.hash == draft.pages[0].source.hash,
              source.quotes == draft.pages[0].source.quotes, source.authoredGeneration == nil else { throw AIAnalysisError.stale }
        let row = realm.object(ofType: RealmManualDialogueDirectCursor.self, forPrimaryKey: draft.novelID)
            ?? RealmManualDialogueDirectCursor()
        if row.realm == nil {
            row.novelID = draft.novelID
            realm.add(row)
        }
        if row.runID == run { return }
        row.runID = run; row.chapter = 0; row.phase = ""; row.contentHash = ""; row.ruleIdentity = rule
    }

    static func applyDirectCompletedPhases(realm: Realm, draft: AIBatchDraft) throws -> AIAnalysisApplySummary {
        guard realm.isInWriteTransaction, let run = draft.directRunID,
              UUID(uuidString: run) != nil else { throw AIAnalysisError.stale }
        try draft.validateStructure()
        let rule = try batchRule(realm: realm, novelID: draft.novelID, allowUnconfigured: !draft.phases.infersSpeakers)
        guard rule == draft.ruleIdentity else { throw AIAnalysisError.stale }
        guard let saved = realm.object(ofType:RealmManualDialogueDirectCursor.self,forPrimaryKey:draft.novelID),
              saved.runID == run, saved.ruleIdentity == rule else { throw AIAnalysisError.stale }
        func order(_ mode: AIAnalysisMode) -> Int { mode == .people ? 0 : 1 }
        let prior: (Int, Int)?
        if saved.chapter == 0 {
            guard saved.phase.isEmpty, saved.contentHash.isEmpty else { throw AIAnalysisError.stale }
            prior = nil
        } else {
            guard let page = draft.pages.first(where: {$0.chapter == saved.chapter}),
                  let mode = AIAnalysisMode(rawValue: saved.phase), page.source.hash == saved.contentHash,
                  (mode == .people ? draft.phases.extractsPeople && page.newPeople != nil
                                   : draft.phases.infersSpeakers && page.dialogue != nil) else { throw AIAnalysisError.stale }
            prior = (saved.chapter, order(mode))
        }
        var summary = AIAnalysisApplySummary()
        for page in draft.pages {
            let phases: [AIAnalysisMode] = (draft.phases.extractsPeople && page.newPeople != nil ? [.people] : [])
                + (draft.phases.infersSpeakers && page.dialogue != nil ? [.dialogue] : [])
            let remaining = phases.filter { mode in
                guard let prior else { return true }
                return (page.chapter, order(mode)) > prior
            }
            guard !remaining.isEmpty else { continue }
            let fresh = try snapshot(realm: realm, novelID: draft.novelID, chapter: page.chapter)
            guard fresh.hash == page.source.hash, fresh.quotes == page.source.quotes,
                  fresh.authoredGeneration == nil, page.source.authoredGeneration == nil
            else { throw AIAnalysisError.stale }
            for mode in remaining {
                if mode == .people {
                    guard let candidates = page.newPeople else { throw AIAnalysisError.stale }
                    let evidenceSource = try AIBatchDraft.source(page.source, voiceCandidates: page.extractionVoices ?? [])
                    var currentPeople = fresh.people
                    for candidate in candidates where draft.isAccepted(candidate.id) {
                        // No write over a UUID already present (including tombstones),
                        // no replacement based only on a shared display name.
                        guard realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: candidate.id) == nil,
                              AIPersonMatching.exact(candidate.name, in: currentPeople).isEmpty else { continue }
                        let row = RealmManualDialoguePerson()
                        row.id = candidate.id; row.novelID = draft.novelID; row.name = candidate.name
                        if let voice = candidate.recommendedVoice {
                            row.speakerID = (try? checkedVoice(voice, proposal: .init(id: candidate.id,
                                name: candidate.name, evidence: candidate.evidence, selectedVoice: voice),
                                snapshot: evidenceSource, realm: realm)) ?? ""
                        }
                        if let style = candidate.avatarStyle {
                            row.avatarStyleJSON = String(decoding: try JSONEncoder().encode(style), as: UTF8.self)
                        }
                        ManualDialogueAIReview.markPerson(row,chapter:page.chapter,hash:fresh.hash)
                        realm.add(row)
                        currentPeople.append(.init(id: row.id, name: row.name, speakerID: row.speakerID))
                        summary.newPeople += 1
                    }
                    if let suggestions=page.aliasSuggestions {
                        try saveAliasReviews(realm:realm,novelID:draft.novelID,snapshot:fresh,suggestions:suggestions)
                    }
                    if page.skippedPeopleExtraction != true {
                        ManualDialoguePeopleCompletion.mark(realm,novelID:draft.novelID,chapter:page.chapter,hash:fresh.hash,rule:rule)
                    }
                } else {
                    var rows: [ManualDialogueAssignment] = []
                    let quotes = Dictionary(uniqueKeysWithValues: fresh.quotes.map { ($0.id, $0) })
                    for proposal in draft.effectiveQuotes(page) where draft.mayApply(proposal) {
                        guard let personID = proposal.personID, let quote = quotes[proposal.id],
                              !fresh.protects(quote.range), !page.source.protects(quote.range),
                              let person = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: personID),
                              person.novelID == draft.novelID, !person.isDeleted, person.aiReviewState.isEmpty else { continue }
                        var row = ManualDialogueAssignment()
                        row.novelID = draft.novelID; row.chapterNumber = page.chapter; row.contentHash = fresh.hash
                        row.location = quote.range.location; row.length = quote.range.length
                        row.kind = "person"; row.personID = personID
                        row.aiReviewOrigin = ManualDialogueAIReview.assignmentOrigin
                        rows.append(row)
                    }
                    try FixedChapterDialogueAssignments.append(realm, rows)
                    summary.assignments += rows.count
                }
                saved.chapter = page.chapter; saved.phase = mode.rawValue; saved.contentHash = fresh.hash
            }
        }
        return summary
    }

    /// The selected range is traversed in order; retain only its current persisted bulk.
    private struct SelectedBodies {
        var bulkNumber:Int?
        var byChapter:[Int:Story]=[:]
        mutating func story(realm:Realm,novelID:String,chapter:Int)throws->Story? {
            let key=RealmStoryBulk.CalcBulkChapterNumber(chapterNumber:chapter)
            if key != bulkNumber {
                byChapter.removeAll(keepingCapacity:true)
                if let bulk=RealmStoryBulk.SearchStoryBulkWith(realm:realm,novelID:novelID,chapterNumber:chapter),
                   let data=bulk.LoadCreamAssetBinary(),
                   let stories=RealmStoryBulk.StoryZipedAssetToStoryArray(zipedData:data) {
                    try Task.checkCancellation()
                    for story in stories where story.novelID==novelID && byChapter[story.chapterNumber]==nil {
                        byChapter[story.chapterNumber]=story
                    }
                }
                bulkNumber=key
            }
            return byChapter[chapter]
        }
    }
    static func completedPeoplePages(realm:Realm,novelID:String,range:ClosedRange<Int>,rule:String)throws->[Int] {
        let stamps=ManualDialoguePeopleCompletion.scoped(realm,novelID:novelID,range:range,rule:rule)
        var bodies=SelectedBodies()
        return try stamps.keys.sorted().filter{chapter in
            try Task.checkCancellation()
            guard let story=try bodies.story(realm:realm,novelID:novelID,chapter:chapter) else{return false}
            return ManualDialoguePeopleCompletion.matches(stamps,chapter:chapter,hash:ManualDialogueDetector.hash(story.content),rule:rule)
        }
    }
    /// A caller must open a Realm on the same thread as this operation.
    static func consentPhasePlan(realm:Realm,draft:AIBatchDraft,rule:String)throws->AIBatchDraft.PhasePlan {
        let novelID=draft.novelID
        guard let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),!novel.isDeleted,
              try batchRule(realm:realm,novelID:novelID,allowUnconfigured:!draft.phases.infersSpeakers)==rule,
              AIBatchDraft.validRange(first:draft.first,last:draft.last) else{throw AIAnalysisError.stale}
        let detector=DialogueRuleStore.effective(realm:realm,novelID:novelID)
        let stamps: [Int:String] = draft.phases.extractsPeople && draft.skipsEarlierPeople
            ? ManualDialoguePeopleCompletion.scoped(realm,novelID:novelID,range:draft.first...draft.last,rule:rule) : [:]
        var bodies=SelectedBodies()
        return try draft.phasePlan(rule:rule) {chapter,page in
            guard let story=try bodies.story(realm:realm,novelID:novelID,chapter:chapter) else{throw AIAnalysisError.stale}
            if let page {
                let current=try snapshot(realm:realm,story:story,includeVoiceOnly:false)
                try draft.validatePage(page,rule:rule,current:current)
                let saved=page.newPeople==nil && page.stage==nil &&
                    ManualDialoguePeopleCompletion.matches(stamps,chapter:chapter,hash:current.hash,rule:rule)
                return .init(earlierPeopleSaved:saved,dialogueNeeded:!current.quotes.allSatisfy{current.protects($0.range)})
            }
            guard story.content.utf8.count<=1_000_000,
                  let ranges=ManualDialogueDetector.boundedRanges(story.content,rule:detector,limit:2000)
            else{throw AIAnalysisError.limit}
            let stored=try FixedChapterDialogueAssignments.read(realm,novelID:novelID,chapter:chapter)
            let comparesSpeakers=draft.phases.infersSpeakers && !ranges.isEmpty
            let hash=stamps[chapter] != nil || (comparesSpeakers && stored?.entries.isEmpty==false)
                ? ManualDialogueDetector.hash(story.content) : ""
            let saved=ManualDialoguePeopleCompletion.matches(stamps,chapter:chapter,hash:hash,rule:rule)
            guard comparesSpeakers else{return .init(earlierPeopleSaved:saved,dialogueNeeded:false)}
            guard let value=stored,!value.entries.isEmpty,value.bodyHash==hash
            else{return .init(earlierPeopleSaved:saved,dialogueNeeded:true)}
            let protected=Set(value.entries.lazy.filter(FixedChapterDialogueAssignments.isOrdinary).map(\.range))
            return .init(earlierPeopleSaved:saved,dialogueNeeded:!ranges.allSatisfy{protected.contains($0)})
        }
    }
    static func snapshot(realm:Realm,novelID:String,chapter:Int,includeVoiceOnly:Bool=false)throws->AIAnalysisSnapshot {
        guard let novel=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),!novel.isDeleted,
              let story=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:chapter) else{throw AIAnalysisError.stale}
        return try snapshot(realm:realm,story:story,includeVoiceOnly:includeVoiceOnly)
    }

    private static func snapshot(realm:Realm,story:Story,includeVoiceOnly:Bool)throws->AIAnalysisSnapshot {
        let novelID=story.novelID,chapter=story.chapterNumber
        // Sending and applying need the persisted body, not the shared reader's stale story/bulk caches.
        let content=story.content,hash=ManualDialogueDetector.hash(content)
        let people=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState = ''",novelID).map{AIAnalysisPerson(id:$0.id,name:$0.name,speakerID:$0.speakerID,aliases:Array($0.aliases))}
        let assignments=FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:chapter).filter{$0.contentHash==hash && ManualDialogueStore.includesAssignment($0,realm:realm)}
        let ranges = ManualDialogueDetector.candidates(content, rule: DialogueRuleStore.effective(realm: realm, novelID: novelID)).map(\.range)
        let activeRanges = Set(ranges)
        let activeAssignments = assignments.filter { activeRanges.contains(NSRange(location:$0.location,length:$0.length)) }
        let clearRanges=Set(try FixedChapterDialogueAssignments.effective(realm,novelID:novelID,chapter:chapter,bodyHash:hash)
            .filter{$0.kind=="clear"}.map(\.range)).intersection(activeRanges)
        let protected=Set(activeAssignments.map{NSRange(location:$0.location,length:$0.length)}).union(clearRanges)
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
        let avatars=realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@ AND isDeleted = false AND aiReviewState = ''",novelID).sorted(byKeyPath:"id").compactMap{p -> ManualDialogueAvatarStyle? in
            let style=ManualDialogueAvatarStyle.decode(p.avatarStyleJSON) ?? ManualDialogueAvatar.initial(personID:p.id)
            return style.userImageID==nil ? style:nil
        }
        return try .init(novelID:novelID,chapter:chapter,content:content,people:Array(people),ranges:ranges,protectedRanges:protected,existingSpeakers:existing,voiceCandidates:SpeakerAICandidate.available(realm:realm),localAvatarStyles:Array(avatars),voiceOnlyPersonIDs:includeVoiceOnly ? voiceOnlyPersonIDs(in:Array(people),realm:realm):nil)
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
        let normalized = try updates.map { (id, values) in
            let canonical = people[id]!.name
            let aliases = try CharacterAliases.normalized(values, canonical: canonical)
            _ = try CharacterAliases.encode(aliases, canonical: canonical)
            return (id, aliases)
        }
        for (id,aliases) in normalized {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),!person.isDeleted else{throw AIAnalysisError.stale}
            person.replaceAliases(aliases);person.updatedDate=Date();ManualDialogueAIReview.confirmPerson(person)
        }
        for (id,voice) in voiceUpdates {
            guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id),!person.isDeleted else{throw AIAnalysisError.stale}
            person.speakerID=voice;person.updatedDate=Date();ManualDialogueAIReview.confirmPerson(person)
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
                    guard let quote=snapshot.quotes.first(where:{$0.id==proposal.id}),let a=FixedChapterDialogueAssignments.find(realm,novelID:snapshot.novelID,chapter:snapshot.chapter,id:assignmentIDs[proposal.id]!),a.novelID==snapshot.novelID,a.chapterNumber==snapshot.chapter,a.contentHash==snapshot.hash,a.location==quote.range.location,a.length==quote.range.length,a.kind=="person",a.personID==proposal.personID else{throw AIAnalysisError.stale}
                }
                return present.count
            }
        }
        try validate(realm:realm,snapshot:snapshot,allowAddedPeople:true)
        guard Set(proposals.map(\.id)).count==proposals.count,Set(proposals.map(\.id))==Set(snapshot.quotes.map(\.id)),selected.isSubset(of:Set(proposals.map(\.id))) else{throw AIAnalysisError.invalidResult}
        let people=Set(snapshot.people.map(\.id)),byQuote=Dictionary(uniqueKeysWithValues:snapshot.quotes.map{($0.id,$0)})
        let current=try self.snapshot(realm:realm,novelID:snapshot.novelID,chapter:snapshot.chapter)
        var additions:[ManualDialogueAssignment]=[]
        for proposal in proposals where selected.contains(proposal.id) {
            guard let person=proposal.personID,people.contains(person),let quote=byQuote[proposal.id] else{throw AIAnalysisError.invalidResult}
            guard !snapshot.protects(quote.range),!current.protects(quote.range) else{throw AIAnalysisError.protectedAssignment}
            var a=ManualDialogueAssignment();if let id=assignmentIDs[proposal.id]{a.id=id};a.novelID=snapshot.novelID;a.chapterNumber=snapshot.chapter;a.contentHash=snapshot.hash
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
        let id:String,name:String,speakerID:String,updated:Date
        let aliases:[String]
        init(_ p:RealmManualDialoguePerson){id=p.id;name=p.name;aliases=Array(p.aliases);speakerID=p.speakerID;updated=p.updatedDate}
    }
    struct AssignmentState:Equatable {
        let id:String,chapter:Int,hash:String,location:Int,length:Int,kind:String,person:String,speaker:String,updated:Date
        init(_ a:ManualDialogueAssignment){id=a.id;chapter=a.chapterNumber;hash=a.contentHash;location=a.location;length=a.length;kind=a.kind;person=a.personID;speaker=a.speakerID;updated=a.updatedDate}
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
        let references=FixedChapterDialogueAssignments.rows(realm,novelID:novelID)
            .filter{$0.kind=="person" && $0.personID==sourceID}.sorted{$0.id<$1.id}.map(AssignmentState.init)
        var choices:[String]=[]
        if let target {
            choices=[target.speakerID,source.speakerID].filter{AIAnalysisRealmStore.hasValidSpeechSetting($0,realm:realm)}.reduce(into:[]){if !$0.contains($1){$0.append($1)}}
            if choices.isEmpty{choices=[target.speakerID]}
        }
        return .init(novelID:novelID,source:PersonState(source),target:target.map(PersonState.init),assignments:Array(references),voiceChoices:choices)
    }
    static func mergedAliases(realm:Realm,source:RealmManualDialoguePerson,target:RealmManualDialoguePerson,
                              checkCanonical:Bool=false)throws->[String] {
        let from=Array(source.aliases)
        let to=Array(target.aliases)
        let aliases=try CharacterAliases.normalized(to+[source.name]+from,canonical:target.name)
        let checked=checkCanonical ? aliases+[target.name] : aliases
        for other in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@",target.novelID) where other.id != source.id && other.id != target.id {
            let names=Set([other.name]+Array(other.aliases))
            if checked.contains(where:names.contains){throw CharacterAliasError.ambiguous(other.name)}
        }
        _ = try CharacterAliases.encode(aliases,canonical:target.name)
        return aliases
    }
    static func apply(realm:Realm,expected:Preview,speakerID:String?=nil)throws {
        guard realm.isInWriteTransaction,try preview(realm:realm,novelID:expected.novelID,sourceID:expected.source.id,targetID:expected.target?.id)==expected,
              let source=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:expected.source.id) else{throw AIAnalysisError.stale}
        var mergedAliases:[String]?
        if let targetState=expected.target {
            guard let speakerID,expected.voiceChoices.contains(speakerID) else{throw AIAnalysisError.invalidResult}
            guard let target=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:targetState.id) else{throw AIAnalysisError.stale}
            mergedAliases=try Self.mergedAliases(realm:realm,source:source,target:target)
        }
        // All checks above precede mutation, including callers catching inside a transaction.
        for state in expected.assignments {
            guard let assignment=FixedChapterDialogueAssignments.find(realm,novelID:expected.novelID,chapter:state.chapter,id:state.id) else{throw AIAnalysisError.stale}

                let old=FixedChapterDialogueAssignments.entry(assignment)
                let next=expected.target.map{FixedChapterDialogueAssignments.Entry(location:old.location,length:old.length,kind:old.kind,
                    personID:$0.id,speakerID:old.speakerID,writeID:old.writeID,updated:Date(),reviewState:old.reviewState,
                    reviewOrigin:ManualDialogueAIReview.isUnconfirmed(old.reviewOrigin ?? "") ? nil:old.reviewOrigin)}
                try FixedChapterDialogueAssignments.replace(realm,row:assignment,with:next)
        }
        if let targetState=expected.target,let target=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:targetState.id) {
            target.replaceAliases(mergedAliases!);target.speakerID=speakerID!;target.updatedDate=Date()
            ManualDialogueAIReview.confirmPerson(target)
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
