import XCTest
import RealmSwift
import CloudKit
@testable import NovelSpeaker

final class SpeakerAIProfileTests:XCTestCase {
    private func realm() throws -> Realm {try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString))}
    func testDefaultsAndUserAttributesDoNotChangeNameOrVoice() throws {
        let db=try realm(),s=RealmSpeakerSetting();s.name="既存の自由名";s.voiceIdentifier="old-voice"
        try db.write{db.add(s)}
        XCTAssertFalse(s.aiVoiceCandidate);XCTAssertTrue(SpeakerAIProfile(s).isEmpty)
        try db.write{SpeakerAIProfile(gender:"不明",age:"成人",features:"ゆっくり",other:"").write(to:s);s.aiVoiceBinding=SpeakerAIProfile.binding(s)}
        XCTAssertEqual(s.name,"既存の自由名");XCTAssertEqual(s.voiceIdentifier,"old-voice");XCTAssertFalse(SpeakerAIProfile.needsReview(s))
        try db.write{s.voiceIdentifier="new-voice"}
        XCTAssertTrue(SpeakerAIProfile.needsReview(s));XCTAssertEqual(SpeakerAIProfile(s).features,"ゆっくり")
        XCTAssertNotNil(SpeakerAIProfile.unavailableReason(s,realm:db))
    }
    func testOpaqueCandidatePayloadContainsOnlyIDAndFourAttributes() {
        let s=RealmSpeakerSetting();s.name="秘密の自由名";s.displayName="別の秘密名";s.aiOtherFeatures="低く落ち着いた声"
        let c=SpeakerAICandidate(s),data=try! JSONSerialization.data(withJSONObject:c.payload)
        XCTAssertEqual(Set(c.payload.keys),["candidate_id","gender_impression","age_impression","voice_features","other_features"])
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("秘密"));XCTAssertTrue(c.id.hasPrefix("v-"))
        let first=c.revision;s.rate=0.75;XCTAssertNotEqual(SpeakerAICandidate(s).revision,first)
    }
    func testAttributeBoundsAllowUnknownAndEmpty() {
        XCTAssertTrue(SpeakerAIProfile().isValid)
        XCTAssertFalse(SpeakerAIProfile(features:String(repeating:"あ",count:513)).isValid)
        XCTAssertFalse(SpeakerAIProfile(age:String(repeating:"😀",count:512),features:String(repeating:"😀",count:512),other:"x").isValid)
    }
    func testOldFixtureMigrationLeavesCandidateOffAndPreservesNames() throws {
        let source=try XCTUnwrap(Bundle(for:Self.self).url(forResource:"SpeakerDisplayNameSchema24",withExtension:"fixture"))
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true);defer{try? FileManager.default.removeItem(at:directory)}
        let file=directory.appendingPathComponent("migration.realm");try FileManager.default.copyItem(at:source,to:file)
        let db=try Realm(configuration:.init(fileURL:file,schemaVersion:RealmUtil.currentSchemaVersion,migrationBlock:RealmUtil.MigrateFunc))
        let old=try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"旧設定"))
        XCTAssertFalse(old.aiVoiceCandidate);XCTAssertTrue(SpeakerAIProfile(old).isEmpty);XCTAssertEqual(old.displayTitle,"旧設定")
    }
}

extension SpeakerAIProfileTests {
    func testSourceFillIsExplicitEmptyOnlyAndCannotApproveChangedVoice() throws {
        let db=try realm(),asset=RealmIrodoriVoiceAsset(),s=RealmSpeakerSetting()
        let attrs=["attributes":["gender_impression":"neutral","age_impression":"成人","voice_features":"柔らかい","voice_role":"語り"]]
        let info=IrodoriCatalogProvenance(version:1,catalogID:"synthetic",catalogURL:"https://example.invalid/catalog.json",internalVoiceID:asset.id,voiceSHA256:String(repeating:"a",count:64),entryJSON:String(decoding:try JSONSerialization.data(withJSONObject:attrs),as:UTF8.self))
        let raw:[String:Any]=["source":"embedding","codecSHA256":"","checkpoint":"fixture","layout":1,"minimumRuntime":"0.0","catalogInfo":try JSONSerialization.jsonObject(with:JSONEncoder().encode(info))]
        asset.compatibilityJSON=String(decoding:try JSONSerialization.data(withJSONObject:raw),as:UTF8.self)
        s.type="IRODORI";s.voiceIdentifier=asset.id;s.aiVoiceFeatures="ユーザーの値"
        try db.write{db.add(asset);db.add(s);SpeakerAIProfile.fillEmptyFromSource(s,realm:db)}
        XCTAssertEqual(s.aiGenderImpression,"neutral");XCTAssertEqual(s.aiVoiceFeatures,"ユーザーの値")
        XCTAssertTrue(SpeakerAIProfile.needsReview(s))
        try db.write{s.aiVoiceBinding=SpeakerAIProfile.binding(s);s.aiAgeImpression=""}
        XCTAssertEqual(s.aiAgeImpression,"") // no read-time or reload-time auto refill
        try db.write{SpeakerAIProfile.fillEmptyFromSource(s,realm:db)}
        XCTAssertEqual(s.aiAgeImpression,"成人")
    }
    func testOldCloudRecordMissingFieldsKeepsExplicitUserValues() throws {
        let db=try realm(),s=RealmSpeakerSetting();s.name="synthetic-sync";s.aiGenderImpression="masculine";s.aiVoiceFeatures="手動";s.aiVoiceCandidate=true;s.aiVoiceBinding="confirmed"
        try db.write{db.add(s)}
        let record=s.record
        for key in SpeakerAIProfile.persistedKeys {record[key]=nil}
        SpeakerDisplayNameSyncObject(configuration:db.configuration).add(record:record);db.refresh()
        let current=try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:s.name))
        XCTAssertEqual(current.aiVoiceFeatures,"手動");XCTAssertEqual(current.aiGenderImpression,"masculine");XCTAssertTrue(current.aiVoiceCandidate);XCTAssertEqual(current.aiVoiceBinding,"confirmed")
    }
}

@MainActor final class AIVoiceRecommendationTests:XCTestCase {
    let text="花子は落ち着いた口調で言った。太郎は元気よく答えた。"
    func setting(_ id:String="private-voice",allowed:Bool=true)->RealmSpeakerSetting {
        let s=RealmSpeakerSetting();s.name=id;s.displayName="AIへ送らない自由名";s.voiceIdentifier="";s.aiVoiceCandidate=allowed
        SpeakerAIProfile(gender:"不明",age:"成人",features:"穏やかな話し方",other:"語り向き").write(to:s);s.aiVoiceBinding=SpeakerAIProfile.binding(s);return s
    }
    func snapshot(_ voices:[SpeakerAICandidate])throws->AIAnalysisSnapshot {try .init(novelID:"voice-synthetic",chapter:1,content:text,people:[],ranges:[],protectedRanges:[],voiceCandidates:voices)}
    func response(id:String,reason:String="穏やかな話し方が本文の描写に合う")throws->String {String(decoding:try JSONSerialization.data(withJSONObject:["people":[["candidate_id":"p0","name":"花子","evidence":"花子は落ち着いた口調で言った。","voice_candidate_id":id,"voice_reason":reason]]]),as:UTF8.self)}
    func fixture()throws->(Realm,RealmSpeakerSetting,AIAnalysisSnapshot) {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)),s=setting()
        let novelID="voice-synthetic-"+UUID().uuidString
        try db.write {let n=RealmNovel();n.novelID=novelID;n.title="人工本文";db.add(n);db.add(s)
            RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:text,novelID:novelID,chapterNumber:1,downloadDate:Date()))}
        return (db,s,try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:1))
    }
    func testPromptSendsOnlyOpaqueVoiceIDAndAttributesAndBudgetIncludes100Candidates()throws {
        let values=(0..<110).map{SpeakerAICandidate(setting("private-\($0)"))},snap=try snapshot(values)
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:[])
        let prompt=try AIAnalysisPlanner.prompt(snap,mode:.people,chunk:chunk,context:65536)
        let raw=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any]),voices=try XCTUnwrap(raw["voice_candidates"] as? [[String:String]])
        XCTAssertEqual(voices.count,110);XCTAssertFalse(prompt.user.contains("private-"));XCTAssertFalse(prompt.user.contains("AIへ送らない自由名"))
        XCTAssertTrue(voices.allSatisfy{Set($0.keys)==["candidate_id","gender_impression","age_impression","voice_features","other_features"]})
        let empty=try AIAnalysisPlanner.prompt(snapshot([]),mode:.people,chunk:chunk,context:65536)
        XCTAssertGreaterThan(prompt.estimatedInputTokens,empty.estimatedInputTokens);XCTAssertLessThan(prompt.outputBudget,empty.outputBudget)
        XCTAssertThrowsError(try AIAnalysisPlanner.chunks(snap,mode:.people,context:8192))
    }
    func testParserRejectsOutsideCandidateAndAllowsNoRecommendation()throws {
        let voice=SpeakerAICandidate(setting()),snap=try snapshot([voice]),chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:[])
        let result=try AIAnalysisParser.parse(response(id:voice.id),snapshot:snap,mode:.people,chunk:chunk,sequence:0)
        XCTAssertEqual(result.people.first?.selectedVoice?.speakerID,voice.speakerID)
        XCTAssertThrowsError(try AIAnalysisParser.parse(response(id:"unapproved"),snapshot:snap,mode:.people,chunk:chunk,sequence:0)){XCTAssertEqual(($0 as? AIResponseValidationError)?.reason,"voice-candidate-id")}
        XCTAssertNil(try AIAnalysisParser.parse(response(id:"UNKNOWN",reason:""),snapshot:snap,mode:.people,chunk:chunk,sequence:0).people.first?.selectedVoice)
    }
    func testNewPersonVoicePlanIsAtomicAndRecognizesAlreadyAppliedResult()throws {
        let (db,s,snap)=try fixture(),voice=try XCTUnwrap(snap.voiceCandidates.first)
        let proposal=AIPersonProposal(id:"p0",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:voice,voiceReason:"穏やか")
        let plan=try AIAnalysisRealmStore.peoplePlan(snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:["p0":"new"])
        XCTAssertTrue(db.objects(RealmManualDialoguePerson.self).isEmpty)
        var summary=AIAnalysisApplySummary()
        try db.write{summary=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:[:],plan:plan)}
        XCTAssertEqual(summary.newPeople,1);XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).first?.speakerID,s.name)
        try db.write{summary=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:[:],plan:plan)}
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,1);XCTAssertEqual(summary.newPeople,0);XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count,1)
    }
    func testChangedOrExcludedVoiceRejectsWithoutAddingPerson()throws {
        for field in ["rate","profile","allowed","deleted"] {
            let (db,s,snap)=try fixture(),voice=try XCTUnwrap(snap.voiceCandidates.first)
            let proposal=AIPersonProposal(id:"p0",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:voice)
            try db.write{switch field{case "rate":s.rate=0.9;case "profile":s.aiVoiceFeatures="変化";case "allowed":s.aiVoiceCandidate=false;default:s.isDeleted=true}}
            XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:[:])})
            XCTAssertTrue(db.objects(RealmManualDialoguePerson.self).isEmpty)
        }
    }
    func testManualVoiceChoiceDoesNotRequireAIOptIn()throws {
        let (db,s,snap)=try fixture()
        try db.write{s.aiVoiceCandidate=false}
        let proposal=AIPersonProposal(id:"p0",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:SpeakerAICandidate(s),voiceManuallySelected:true)
        try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:[:])}
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).first?.speakerID,s.name)
    }
    func testAliasAdditionNeverChangesExistingVoice()throws {
        let (db,s,_)=try fixture(),novelID=try XCTUnwrap(db.objects(RealmNovel.self).first?.novelID)
        let p=RealmManualDialoguePerson();p.novelID=novelID;p.name="既存の花子";p.speakerID="manual-fixed"
        try db.write{db.add(p)}
        let snap=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:1)
        let proposal=AIPersonProposal(id:"p0",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:SpeakerAICandidate(s))
        try db.write{_ = try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p0"],mergeTargets:["p0":p.id])}
        XCTAssertEqual(p.speakerID,"manual-fixed");XCTAssertEqual(try CharacterAliases.decode(p.aliasesJSON,canonical:p.name),["花子"])
    }
    func testOldSnapshotAndReviewRoundTripPreserveRecommendationsAndManualEdits()throws {
        let voice=SpeakerAICandidate(setting()),snap=try snapshot([voice])
        var old=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(snap)) as? [String:Any]);old.removeValue(forKey:"voiceCandidates")
        let historical=try JSONDecoder().decode(AIAnalysisSnapshot.self,from:JSONSerialization.data(withJSONObject:old));XCTAssertTrue(historical.voiceCandidates.isEmpty)
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:directory)}
        let store=AIDialogueReviewStore(directory:directory)
        let p=AIPersonProposal(id:"p0",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:voice,voiceReason:"理由",voiceManuallySelected:true)
        let saved=AISavedDialogueReview(snapshot:snap,mode:.people,mergeTargets:["p0":"new"],result:.init(people:[p]),draft:.init(),connectionID:"synthetic",identityHash:"hash")
        try store.save(saved)
        let loaded=try XCTUnwrap(store.load(snap.novelID,1,mode:.people));XCTAssertEqual(loaded.result.people,[p]);XCTAssertEqual(loaded.snapshot.voiceCandidates,[voice])
    }
}


extension SpeakerAIProfileTests {
    func testRealmCopyAndOldNewBackupRestorePreserveExplicitAttributes() throws {
        let source=try realm(),destination=try realm(),s=RealmSpeakerSetting()
        s.name="synthetic-copy";s.displayName="自由名";s.aiGenderImpression="masculine";s.aiVoiceFeatures="手動の特徴";s.aiVoiceCandidate=true;s.aiVoiceBinding=SpeakerAIProfile.binding(s)
        try source.write{source.add(s)}
        try RealmToRealmCopyTool.CopySpeakerSetting(from:source,to:destination,progress:{_ in})
        let copied=try XCTUnwrap(destination.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:s.name))
        for key in SpeakerAIProfile.persistedKeys {XCTAssertEqual(String(describing:s.value(forKey:key)),String(describing:copied.value(forKey:key)),key)}
        try RealmUtil.withTemporaryRealmForTesting(configuration:destination.configuration) {
            let legacy:[String:Any]=["name":s.name,"type":s.type,"voiceIdentifier":s.voiceIdentifier,"locale":s.locale]
            NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray:[legacy] as NSArray,defaultSpeakerSettingID:"unused",progressUpdate:{_ in})
            destination.refresh();XCTAssertEqual(copied.aiVoiceFeatures,"手動の特徴");XCTAssertTrue(copied.aiVoiceCandidate)
            var current=legacy
            for key in SpeakerAIProfile.stringKeys {current[key]=""}
            current["aiVoiceCandidate"]=false
            NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray:[current] as NSArray,defaultSpeakerSettingID:"unused",progressUpdate:{_ in})
            destination.refresh();XCTAssertTrue(SpeakerAIProfile(copied).isEmpty);XCTAssertFalse(copied.aiVoiceCandidate)
            XCTAssertEqual(copied.displayName,"自由名");XCTAssertEqual(copied.voiceIdentifier,s.voiceIdentifier)
        }
    }
}

extension SpeakerAIProfileTests {
    func testNewOnlyCandidateDefaultAndGenderNormalization() throws {
        let db=try realm(),old=RealmSpeakerSetting();old.name="old-off";try db.write{db.add(old)}
        let fresh=try RealmSpeakerSetting.create(realm:db,displayName:"new-on")
        XCTAssertTrue(fresh.aiVoiceCandidate);XCTAssertFalse(old.aiVoiceCandidate)
        XCTAssertEqual(SpeakerAIProfile(gender:"masculine").gender,"masculine")
        XCTAssertEqual(SpeakerAIProfile(gender:"以前の自由文").gender,"")
        let decoded=try JSONDecoder().decode(SpeakerAIProfile.self,from:Data("{\"gender\":\"old free text\"}".utf8));XCTAssertEqual(decoded.gender,"")
        XCTAssertEqual(SpeakerAIProfile.engineTitle("IRODORI"),"Irodori-TTS")
    }
}


extension AIVoiceRecommendationTests {
    func testVoiceOnlyAdoptionUsesExistingPersonAndIsIdempotent() throws {
        let (db,voice,initial)=try fixture(),person=RealmManualDialoguePerson();person.novelID=initial.novelID;person.name="花子";person.speakerID="deleted-setting"
        try db.write{db.add(person)}
        let snap=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1),candidate=try XCTUnwrap(snap.voiceCandidates.first)
        let proposal=AIPersonProposal(id:"p",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:candidate,voiceReason:"穏やか")
        let actions=["p":"voice:"+person.id],plan=try AIAnalysisRealmStore.peoplePlan(snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions)
        var result=AIAnalysisApplySummary()
        try db.write{result=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions,plan:plan)}
        XCTAssertEqual(result.voices,1);XCTAssertEqual(result.newPeople,0);XCTAssertEqual(person.speakerID,voice.name);XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,1)
        try db.write{result=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions,plan:plan)}
        XCTAssertEqual(result.unchanged,1);XCTAssertEqual(person.speakerID,voice.name)
    }
    func testVoiceOnlyAdoptionForEmptySpeakerIDIsIdempotentAndProtectsAppliedVoice() throws {
        let (db,voice,initial)=try fixture(),person=RealmManualDialoguePerson()
        person.novelID=initial.novelID;person.name="花子";person.speakerID=""
        try db.write{db.add(person)}
        let snap=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1)
        let candidate=try XCTUnwrap(snap.voiceCandidates.first)
        let proposal=AIPersonProposal(id:"p",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:candidate)
        let actions=["p":"voice:"+person.id]
        let plan=try AIAnalysisRealmStore.peoplePlan(snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions)
        var result=AIAnalysisApplySummary()
        try db.write{result=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions,plan:plan)}
        XCTAssertEqual(result.voices,1);XCTAssertEqual(result.newPeople,0)
        XCTAssertEqual(person.speakerID,voice.name);XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,1)
        try db.write{result=try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:actions,plan:plan)}
        XCTAssertEqual(result.unchanged,1);XCTAssertEqual(result.voices,0)
        XCTAssertEqual(person.speakerID,voice.name);XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,1)
        let current=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1)
        XCTAssertThrowsError(try db.write{try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:current,proposals:[proposal],selected:["p"],mergeTargets:actions)})
        XCTAssertEqual(person.speakerID,voice.name);XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).count,1)
    }
    func testVoiceOnlyNeverOverwritesLiveSettingOrChangedPerson() throws {
        let (db,voice,initial)=try fixture(),person=RealmManualDialoguePerson();person.novelID=initial.novelID;person.name="花子";person.speakerID=voice.name
        try db.write{db.add(person)}
        let snap=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1),proposal=AIPersonProposal(id:"p",name:"花子",evidence:"花子は落ち着いた口調で言った。",selectedVoice:SpeakerAICandidate(voice))
        XCTAssertThrowsError(try db.write{try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:snap,proposals:[proposal],selected:["p"],mergeTargets:["p":"voice:"+person.id])})
        XCTAssertEqual(person.speakerID,voice.name)
    }
}

final class ManualPersonMaintenanceTests:XCTestCase {
    func fixture()throws->(Realm,RealmManualDialoguePerson,RealmManualDialoguePerson) {
        let db=try Realm(configuration:.init(inMemoryIdentifier:UUID().uuidString)),source=RealmManualDialoguePerson(),target=RealmManualDialoguePerson()
        source.novelID="artificial";source.name="花子さん";source.aliasesJSON="[\"花ちゃん\"]";source.speakerID="source-voice"
        target.novelID=source.novelID;target.name="花子";target.speakerID="target-voice"
        try db.write {
            db.add(source);db.add(target)
            for name in [source.speakerID,target.speakerID]{let s=RealmSpeakerSetting();s.name=name;db.add(s)}
            for chapter in [1,2]{let a=RealmManualDialogueAssignment();a.novelID=source.novelID;a.chapterNumber=chapter;a.kind="person";a.personID=source.id;db.add(a)}
            let direct=RealmManualDialogueAssignment();direct.id="direct";direct.novelID=source.novelID;direct.kind="speaker";direct.personID=source.id;direct.speakerID="source-voice";db.add(direct)
        }
        return(db,source,target)
    }
    func testMergeMovesAllChaptersAliasesAndExplicitVoiceOnly()throws {
        let(db,source,target)=try fixture(),preview=try ManualPersonMaintenance.preview(realm:db,novelID:source.novelID,sourceID:source.id,targetID:target.id)
        XCTAssertEqual(preview.assignments.count,2);XCTAssertEqual(Set(preview.voiceChoices),["source-voice","target-voice"])
        try db.write{try ManualPersonMaintenance.apply(realm:db,expected:preview,speakerID:"source-voice")}
        XCTAssertTrue(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:preview.source.id)?.isDeleted ?? true);XCTAssertFalse(target.isDeleted);XCTAssertEqual(target.name,"花子");XCTAssertEqual(target.speakerID,"source-voice")
        XCTAssertEqual(Set(try CharacterAliases.decode(target.aliasesJSON,canonical:target.name)),["花子さん","花ちゃん"])
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND kind = 'person' AND personID = %@",target.id).count,2)
        XCTAssertEqual(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:"direct")?.speakerID,"source-voice")
        XCTAssertThrowsError(try db.write{try ManualPersonMaintenance.apply(realm:db,expected:preview,speakerID:"source-voice")})
    }
    func testDeleteUnassignsAcrossChaptersWithoutDeletingTextOrDirectAssignments()throws {
        let(db,source,target)=try fixture(),preview=try ManualPersonMaintenance.preview(realm:db,novelID:source.novelID,sourceID:source.id)
        try db.write{try ManualPersonMaintenance.apply(realm:db,expected:preview)}
        XCTAssertTrue(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:preview.source.id)?.isDeleted ?? true);XCTAssertFalse(target.isDeleted)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND kind = 'person'").count,0)
        XCTAssertFalse(try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:"direct")).isDeleted)
        XCTAssertEqual(db.objects(RealmSpeakerSetting.self).count,2)
    }
    func testBulkDeleteRevalidatesEntireSelectionAndKeepsOtherPeopleAndVoices()throws {
        let(db,source,target)=try fixture(),other=RealmManualDialoguePerson(),foreign=RealmManualDialoguePerson()
        other.novelID=source.novelID;other.name="Keep";foreign.novelID="different";foreign.name="Other novel"
        try db.write{db.add(other);db.add(foreign);let a=RealmManualDialogueAssignment();a.novelID=target.novelID;a.kind="person";a.personID=target.id;db.add(a)}
        let ids:Set<String>=[source.id,target.id]
        XCTAssertThrowsError(try ManualPersonMaintenance.previewDeletes(realm:db,novelID:source.novelID,sourceIDs:[source.id,foreign.id]))
        let old=try ManualPersonMaintenance.previewDeletes(realm:db,novelID:source.novelID,sourceIDs:ids)
        try db.write{target.name="Changed"}
        XCTAssertThrowsError(try db.write{try ManualPersonMaintenance.applyDeletes(realm:db,expected:old)})
        XCTAssertFalse(source.isDeleted);XCTAssertFalse(target.isDeleted)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND kind = 'person'").count,3)
        let fresh=try ManualPersonMaintenance.previewDeletes(realm:db,novelID:source.novelID,sourceIDs:ids)
        try db.write{try ManualPersonMaintenance.applyDeletes(realm:db,expected:fresh)}
        for id in ids { XCTAssertTrue(db.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:id)?.isDeleted ?? true) }
        XCTAssertFalse(other.isDeleted);XCTAssertFalse(foreign.isDeleted)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND kind = 'person'").count,0)
        XCTAssertFalse(try XCTUnwrap(db.object(ofType:RealmManualDialogueAssignment.self,forPrimaryKey:"direct")).isDeleted)
        XCTAssertEqual(db.objects(RealmSpeakerSetting.self).filter("isDeleted = false").count,2)
    }
    func testStaleConfirmationAndAliasConflictDoNotPartiallyChangeReferences()throws {
        let(db,source,target)=try fixture(),preview=try ManualPersonMaintenance.preview(realm:db,novelID:source.novelID,sourceID:source.id,targetID:target.id)
        try db.write{source.name="変更後"}
        XCTAssertThrowsError(try db.write{try ManualPersonMaintenance.apply(realm:db,expected:preview,speakerID:"target-voice")})
        let fresh=try ManualPersonMaintenance.preview(realm:db,novelID:source.novelID,sourceID:source.id,targetID:target.id)
        try db.write{let other=RealmManualDialoguePerson();other.novelID=source.novelID;other.name="花ちゃん";db.add(other)}
        XCTAssertThrowsError(try db.write{try ManualPersonMaintenance.apply(realm:db,expected:fresh,speakerID:"target-voice")})
        XCTAssertFalse(source.isDeleted);XCTAssertEqual(target.aliasesJSON,"[]");XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND kind = 'person' AND personID = %@",preview.source.id).count,2)
    }
}

extension AIVoiceRecommendationTests {
    func testBulkDeletionCannotResurrectPeopleFromSavedDialogueDraft()throws {
        let(db,voice,initial)=try fixture(),a=RealmManualDialoguePerson(),b=RealmManualDialoguePerson(),keep=RealmManualDialoguePerson()
        let novelID=initial.novelID,chapterOne="「一」『二』「三」",chapterTwo="「別の章」"
        for (person,name) in [(a,"Synthetic A"),(b,"Synthetic B"),(keep,"Keep")] {person.novelID=novelID;person.name=name;person.speakerID=voice.name}
        let ids:Set<String>=[a.id,b.id]
        try db.write {
            db.add(a);db.add(b);db.add(keep)
            for (chapter,content,people) in [(1,chapterOne,[a.id,b.id]),(2,chapterTwo,[a.id])] {
                RealmStoryBulk.SetStoryWith(realm:db,story:Story(url:"",subtitle:"",content:content,novelID:novelID,chapterNumber:chapter,downloadDate:Date()))
                for (quote,id) in zip(ManualDialogueDetector.candidates(content),people) {
                    let assignment=RealmManualDialogueAssignment();assignment.novelID=novelID;assignment.chapterNumber=chapter
                    assignment.contentHash=ManualDialogueDetector.hash(content);assignment.kind="person";assignment.personID=id
                    assignment.location=quote.range.location;assignment.length=quote.range.length;db.add(assignment)
                }
            }
        }
        let before=try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:1)
        let third=try XCTUnwrap(before.quotes.last),proposal=AIQuoteProposal(id:third.id,personID:a.id)
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:directory)}
        let store=AIDialogueReviewStore(directory:directory)
        let proposals=before.quotes.map{AIQuoteProposal(id:$0.id,personID:$0.id==proposal.id ? proposal.personID:nil)}
        try store.save(.init(snapshot:before,mode:.dialogue,result:.init(quotes:proposals),draft:.init(),connectionID:"synthetic",identityHash:"synthetic"))
        let batch=try ManualPersonMaintenance.previewDeletes(realm:db,novelID:novelID,sourceIDs:ids)
        XCTAssertEqual(batch.reduce(0){$0+$1.assignments.count},3)
        try db.write{try ManualPersonMaintenance.applyDeletes(realm:db,expected:batch)}
        let loaded=try XCTUnwrap(store.load(novelID,1,mode:.dialogue))
        XCTAssertThrowsError(try db.write{_ = try AIAnalysisRealmStore.applyQuotes(realm:db,snapshot:loaded.snapshot,proposals:loaded.result.quotes,selected:[proposal.id])})
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@",novelID).map(\.id),[keep.id])
        XCTAssertFalse(voice.isDeleted);XCTAssertEqual(keep.speakerID,voice.name)
        XCTAssertEqual(db.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND novelID = %@",novelID).count,0)
        XCTAssertEqual(try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:1).content,chapterOne)
        XCTAssertEqual(try AIAnalysisRealmStore.snapshot(realm:db,novelID:novelID,chapter:2).content,chapterTwo)
    }

    func testSavedAIReviewCannotResurrectMergedOrDeletedPeople()throws {
        let(db,_,initial)=try fixture(),source=RealmManualDialoguePerson(),target=RealmManualDialoguePerson()
        source.novelID=initial.novelID;source.name="花子";target.novelID=initial.novelID;target.name="太郎"
        try db.write{db.add(source);db.add(target)}
        let snap=try AIAnalysisRealmStore.snapshot(realm:db,novelID:initial.novelID,chapter:1),proposal=AIPersonProposal(id:"p",name:"花子",evidence:"花子は落ち着いた口調で言った。")
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString);defer{try? FileManager.default.removeItem(at:directory)}
        let store=AIDialogueReviewStore(directory:directory)
        try store.save(.init(snapshot:snap,mode:.people,mergeTargets:["p":"new"],result:.init(people:[proposal]),draft:.init(),connectionID:"synthetic",identityHash:"synthetic"))
        let preview=try ManualPersonMaintenance.preview(realm:db,novelID:initial.novelID,sourceID:source.id,targetID:target.id)
        try db.write{try ManualPersonMaintenance.apply(realm:db,expected:preview,speakerID:preview.voiceChoices[0])}
        let loaded=try XCTUnwrap(store.load(initial.novelID,1,mode:.people))
        XCTAssertThrowsError(try db.write{try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:loaded.snapshot,proposals:loaded.result.people,selected:["p"],mergeTargets:[:])})
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").count,1)
        let deletion=try ManualPersonMaintenance.preview(realm:db,novelID:initial.novelID,sourceID:target.id)
        try db.write{try ManualPersonMaintenance.apply(realm:db,expected:deletion)}
        XCTAssertThrowsError(try db.write{try AIAnalysisRealmStore.applyPeople(realm:db,snapshot:loaded.snapshot,proposals:loaded.result.people,selected:["p"],mergeTargets:[:])})
        XCTAssertEqual(db.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").count,0);XCTAssertNotNil(try store.load(initial.novelID,1,mode:.people))
    }
}


extension AIVoiceRecommendationTests {
    func testVoiceDisplayNameIsExcludedButProfileAttributesAreSent() throws {
        let voice=setting("synthetic-voice-id")
        let label="女性 エッチなお姉さん"
        voice.displayName=label
        let chunk=AIAnalysisChunk(range:NSRange(location:0,length:text.utf16.count),targets:[])
        let nameOnly=try AIAnalysisPlanner.prompt(snapshot([SpeakerAICandidate(voice)]),mode:.people,chunk:chunk,context:65536)
        XCTAssertFalse(nameOnly.user.contains(label))
        XCTAssertFalse(nameOnly.system.contains(label))
        voice.aiOtherFeatures=label
        let attribute=try AIAnalysisPlanner.prompt(snapshot([SpeakerAICandidate(voice)]),mode:.people,chunk:chunk,context:65536)
        let object=try XCTUnwrap(try JSONSerialization.jsonObject(with:Data(attribute.user.utf8)) as? [String:Any])
        let candidates=try XCTUnwrap(object["voice_candidates"] as? [[String:String]])
        XCTAssertEqual(candidates.first?["other_features"],label)
        XCTAssertEqual(Set(candidates[0].keys),["candidate_id","gender_impression","age_impression","voice_features","other_features"])
    }
}

extension SpeakerAIProfileTests {
    @MainActor func testAIProfileRowsAreImmediatelyBeforePronunciationTestForAllEngines() throws {
        let configuration=Realm.Configuration(inMemoryIdentifier:UUID().uuidString,schemaVersion:RealmUtil.currentSchemaVersion)
        try RealmUtil.withTemporaryRealmForTesting(configuration:configuration) {
            let db=try Realm(configuration:configuration)
            for engine in ["VOICEVOX","IRODORI","AVSpeechSynthesizer"] {
                let setting=RealmSpeakerSetting();setting.name="row-order-"+engine;setting.type=engine
                try db.write {db.add(setting)}
                let controller=SpeakerSettingsViewController()
                let section=controller.createSpeakSettingRows(currentSetting:setting)
                let tags=section.allRows.compactMap(\.tag),prefix="SpeakerAI-"+setting.name
                let voice=try XCTUnwrap(tags.firstIndex(of:"VoicevoxStyleRow-"+setting.name))
                let header=try XCTUnwrap(tags.firstIndex(of:prefix+"Header"))
                let test=try XCTUnwrap(tags.firstIndex(of:"TestSpeechButtonRow-"+setting.name))
                XCTAssertLessThan(voice,header,engine);XCTAssertLessThan(header,test,engine)
                XCTAssertTrue(tags[(header+1)..<test].allSatisfy{$0.hasPrefix(prefix)},engine)
            }
        }
    }
}
