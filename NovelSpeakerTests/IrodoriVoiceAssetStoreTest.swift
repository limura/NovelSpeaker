import XCTest
import UniformTypeIdentifiers
import Darwin
import UIKit
import CryptoKit
import RealmSwift
import IceCream
import CloudKit
import SSZipArchive
@testable import NovelSpeaker

final class IrodoriVoiceAssetStoreTest: XCTestCase {
    private var root: URL!
    private var db: Realm!
    private var store: IrodoriVoiceAssetStore!
    private var model: URL!
    private var configuration: IrodoriConfiguration!
    private var previous: Any?
    private var creamFiles: [URL] = []
    private let codec = "67cb1a241c3b75d7c5f46c966fca711e7962422da98f7f32ee2863d39dbe794d"
    private func realm() throws -> Realm {
        try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, objectTypes: [RealmIrodoriVoiceAsset.self, CreamAsset.self, RealmSpeakerSetting.self, RealmManualDialoguePerson.self, RealmManualDialogueChapterAssignments.self]))
    }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        db = try realm(); store = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("originals")); store.refresh(realm: db)
        try FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
        model = IrodoriConfiguration.directory.appendingPathComponent("unit-" + UUID().uuidString + ".gguf")
        try gguf(voice: false).write(to: model)
        configuration = IrodoriConfiguration(model: model.lastPathComponent, instructions: "synthetic")
        previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        configuration.save()
        IrodoriVoiceAssetStore.shared.refresh(realm: db)
    }
    override func tearDownWithError() throws {
        for object in db.objects(RealmIrodoriVoiceAsset.self) {
            if let url = object.voiceFile?.filePath { creamFiles.append(url) }
            if store === IrodoriVoiceAssetStore.shared { try? FileManager.default.removeItem(at: store.originalsDirectory.appendingPathComponent(object.id)) }
        }
        if db.configuration.objectTypes == nil {
            for bulk in db.objects(RealmStoryBulk.self) { if let url = bulk.storyListAsset?.filePath { creamFiles.append(url) } }
        }
        for url in creamFiles { try? FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: model); try? FileManager.default.removeItem(at: root)
        if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") }
        let empty = try realm(); IrodoriVoiceAssetStore.shared.refresh(realm: empty)
        db = nil; store = nil
    }
    private func gguf(voice: Bool, sample: UInt32 = 0, codec: String? = nil, minimum: String = "0.0.0") -> Data {
        var data = Data()
        func n(_ v: UInt64, _ count: Int) { for i in 0..<count { data.append(UInt8((v >> (i * 8)) & 255)) } }
        func string(_ s: String) { n(UInt64(s.utf8.count), 8); data.append(contentsOf: s.utf8) }
        var values = [("general.architecture", voice ? "irodori-tts-voice" : "irodori-tts"), (voice ? "irodori-tts-voice.codec_sha256" : "irodori-tts.codec.sha256", codec ?? self.codec)]
        if voice { values += [("irodori-tts-voice.source", "references"), ("speech.requires", minimum)] }
        data.append(contentsOf: "GGUF".utf8); n(3,4); n(1,8); n(UInt64(values.count + (voice ? 1 : 0)),8)
        for (key,value) in values { string(key); n(8,4); string(value) }
        if voice {
            string("speech.layout"); n(4,4); n(2,4)
            string("latent"); n(2,4); n(1,8); n(1,8); n(0,4); n(0,8)
            while data.count % 32 != 0 { data.append(0) }; n(UInt64(sample),4)
        }
        return data
    }
    @discardableResult private func add(_ sample: UInt32 = 0, codec: String? = nil, minimum: String = "0.0.0") throws -> String {
        let url = root.appendingPathComponent(UUID().uuidString + ".gguf")
        try gguf(voice: true, sample: sample, codec: codec, minimum: minimum).write(to: url)
        return try store.create(realm: db, displayName: "Synthetic", voice: url)
    }
    func testPreparedSignatureDoesNotValidateColdOrChangedModel() throws {
        XCTAssertNil(store.signatureIfPrepared(configuration: configuration))
        try store.prepareModel(configuration: configuration)
        XCTAssertEqual(store.signatureIfPrepared(configuration: configuration), store.signature(configuration: configuration))
        var changed = try Data(contentsOf: model); changed.append(0)
        try changed.write(to: model)
        XCTAssertNil(store.signatureIfPrepared(configuration: configuration), "Changed model needs normal validation, never a display-triggered hash")
    }
    func testColdReaderColorsFindPersistedAudioForRegisteredVoiceBeforePlayback() throws {
        let id = try add()
        let existingIdentity = try store.resolve(voiceIdentifier: id, configuration: configuration).signature
        let cold = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("cold"))
        cold.refresh(realm: db)
        try cold.prepareModel(configuration: configuration)
        XCTAssertNil(cold.signatureIfPrepared(voiceIdentifier: id, configuration: configuration))

        let text = "まだ再生していない本文。"
        let segment = ReaderAudioColorSegment(range: NSRange(location: 0, length: text.utf16.count),
            speech: text, engine: "IRODORI", voice: id, speakerKey: id, key: nil)
        let ready = VoicevoxDiskCacheStore.key(text: text, preparedIrodoriSignature: existingIdentity)
        let resolved = ReaderAudioColorSegment.resolvingPreparedKeys([segment], usesForegroundCPU: false) {
            cold.signatureForReaderColors(voiceIdentifier: $0, configuration: configuration)
        }
        XCTAssertEqual(resolved.first?.key, ready)
        XCTAssertNotNil(resolved.first?.availableFill(ready: [ready]))
    }

    func testReaderColorPreparationDoesNotHashAnUnpreparedModelOrApplyRemovedVoice() throws {
        let id = try add()
        let cold = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("cold"))
        cold.refresh(realm: db)
        XCTAssertNil(cold.signatureForReaderColors(voiceIdentifier: id, configuration: configuration))
        XCTAssertNil(cold.signatureIfPrepared(configuration: configuration))
        try cold.prepareModel(configuration: configuration)
        try store.delete(realm: db, id: id)
        cold.refresh(realm: db)
        XCTAssertNil(cold.signatureForReaderColors(voiceIdentifier: id, configuration: configuration))
    }
    func testCreateAssignResolveAndRenamePreservesContentIdentity() throws {
        let id = try add(); XCTAssertEqual(IrodoriVoiceAssetStore.canonicalID(id), id)
        let speaker = RealmSpeakerSetting(); speaker.name = "synthetic-speaker"
        try db.write { db.add(speaker) }; try store.assign(realm: db, speakerID: speaker.name, assetID: id)
        XCTAssertEqual(speaker.type, "IRODORI"); XCTAssertEqual(speaker.voiceIdentifier, id)
        let input = try store.resolve(voiceIdentifier: speaker.voiceIdentifier, configuration: configuration)
        XCTAssertEqual(input.voiceSHA256, db.objects(RealmIrodoriVoiceAsset.self).first?.contentSHA256)
        XCTAssertNotNil(input.voice); let key = input.signature
        try db.write { speaker.irodoriFallbackVoiceIdentifier = "fixture-system-fallback" }
        XCTAssertEqual(speaker.voiceIdentifier, id)
        XCTAssertEqual(try store.resolve(voiceIdentifier: speaker.voiceIdentifier, configuration: configuration).signature, key)
        try store.rename(realm: db, id: id, displayName: "Renamed")
        XCTAssertEqual(try store.resolve(voiceIdentifier: id, configuration: configuration).signature, key)
        XCTAssertEqual(RealmUtil.currentSchemaVersion, 43)
    }
    func testSentencePolicyInvalidatesOldAudioIdentity() throws {
        let id = try add()
        let input = try store.resolve(voiceIdentifier: id, configuration: configuration)
        let old = [IrodoriVoiceAssetStore.runtimeVersion, input.modelSHA256, input.voiceSHA256, configuration.instructions, "steps=4", "seed=1", "wav24k16-v1"]
        func digest(_ fields: [String]) throws -> String {
            SHA256.hash(data: try JSONEncoder().encode(fields)).map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertNotEqual(input.signature, try digest(old))
        let beforePadding = try digest(old + [IrodoriTextChunker.policyVersion])
        XCTAssertNotEqual(input.signature,beforePadding)
        XCTAssertEqual(input.signature, try digest(old + [IrodoriTextChunker.policyVersion,IrodoriSentencePause.policyVersion]))
    }
    func testIdenticalVoicesShareCacheAcrossUUIDsAndDisplayNames() throws {
        let a = try add(), b = try add(), c = try add(1)
        XCTAssertNotEqual(a,b)
        XCTAssertEqual(store.signature(voiceIdentifier: a, configuration: configuration), store.signature(voiceIdentifier: b, configuration: configuration))
        XCTAssertNotEqual(store.signature(voiceIdentifier: a, configuration: configuration), store.signature(voiceIdentifier: c, configuration: configuration))
        var changed = configuration!; changed.instructions = "other"
        XCTAssertNotEqual(store.signature(voiceIdentifier: a, configuration: configuration), store.signature(voiceIdentifier: a, configuration: changed))
    }
    func testDeletionPreservesAssignmentAndLocalOriginal() throws {
        let id = try add(); let speaker = RealmSpeakerSetting(); speaker.name = "speaker"
        try db.write { db.add(speaker) }; try store.assign(realm: db, speakerID: speaker.name, assetID: id)
        let original = store.originalsDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let marker = original.appendingPathComponent("owner-original"); try Data([1,2]).write(to: marker)
        let before = store.signature(voiceIdentifier: id, configuration: configuration)
        try store.delete(realm: db, id: id)
        XCTAssertEqual(store.state(voiceIdentifier: id, configuration: configuration), .deleted)
        XCTAssertEqual(speaker.voiceIdentifier,id); XCTAssertEqual(try Data(contentsOf: marker),Data([1,2]))
        XCTAssertNotEqual(before,store.signature(voiceIdentifier: id, configuration: configuration))
    }
    func testLocalLibraryTrashRestoresWithoutCloudTombstoneOrFileChanges() throws {
        let wav = root.appendingPathComponent("trash-source.wav")
        try IrodoriRuntime.wav([Float](repeating:0.1,count:4800),rate:48000).write(to:wav)
        let package = root.appendingPathComponent("trash-package")
        _ = try IrodoriReferenceAudioStore.importAudio(source:wav,destination:package)
        let voice = root.appendingPathComponent("trash-voice.gguf");try gguf(voice:true).write(to:voice)
        let id = try store.create(realm:db,displayName:"Trash fixture",voice:voice,originalPackage:package)
        let asset = try XCTUnwrap(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id))
        let updated = asset.updatedDate, hash = asset.contentSHA256
        let file = try XCTUnwrap(asset.voiceFile?.filePath)
        let signature = store.signature(voiceIdentifier:id,configuration:configuration)
        try store.setLibraryTrashed(realm:db,id:id,trashed:true)
        XCTAssertFalse(asset.isDeleted);XCTAssertEqual(asset.updatedDate,updated);XCTAssertEqual(asset.contentSHA256,hash)
        XCTAssertEqual(try store.libraryTrashIDs(),[id]);XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(file,maximum:IrodoriVoiceAssetStore.maximumVoiceBytes),hash)
        XCTAssertEqual(store.signature(voiceIdentifier:id,configuration:configuration),signature)
        XCTAssertEqual(try store.resolve(voiceIdentifier:id).voiceSHA256,hash)
        let reopened = IrodoriVoiceAssetStore(originalsDirectory:store.originalsDirectory)
        XCTAssertEqual(try reopened.libraryTrashIDs(),[id])
        let archive=root.appendingPathComponent("trashed-full-backup")
        try store.exportArchive(realm:db,destination:archive,includeOriginals:true)
        let destination=try realm();let restored=IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("trash-restored"))
        try restored.restoreArchive(realm:destination,source:archive,includeOriginals:true)
        XCTAssertFalse(try XCTUnwrap(destination.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id)).isDeleted)
        XCTAssertTrue(try restored.libraryTrashIDs().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath:restored.originalsDirectory.appendingPathComponent(id).path))
        let light = root.appendingPathComponent("trashed-light-backup")
        try store.exportArchive(realm:db,destination:light)
        let lightRealm = try realm(), lightStore = IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("light-originals"))
        try lightStore.restoreArchive(realm:lightRealm,source:light)
        XCTAssertFalse(try XCTUnwrap(lightRealm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id)).isDeleted)
        lightStore.refresh(realm:lightRealm)
        XCTAssertEqual(try lightStore.resolve(voiceIdentifier:id).voiceSHA256,hash)
        XCTAssertFalse(FileManager.default.fileExists(atPath:lightStore.originalsDirectory.appendingPathComponent(id).path))
        try reopened.setLibraryTrashed(realm:db,id:id,trashed:false)
        XCTAssertTrue(try store.libraryTrashIDs().isEmpty);XCTAssertEqual(asset.id,id)
        XCTAssertEqual(try store.resolve(voiceIdentifier:id).voiceSHA256,hash)
    }
    func testLibraryTrashRejectsEveryActiveSpeakerReferenceAndLeavesDialogueUntouched() throws {
        let id=try add()
        let speaker=RealmSpeakerSetting();speaker.name="another-speaker"
        let person=RealmManualDialoguePerson();person.novelID="trash-fixture";person.speakerID=speaker.name
        var assignment=ManualDialogueAssignment();assignment.novelID=person.novelID;assignment.chapterNumber=1;assignment.length=1;assignment.kind="person";assignment.personID=person.id
        try db.write {db.add(speaker);db.add(person);try FixtureDialogue.insert(assignment,in:db)}
        try store.assign(realm:db,speakerID:speaker.name,assetID:id)
        XCTAssertThrowsError(try store.setLibraryTrashed(realm:db,id:id,trashed:true))
        XCTAssertTrue(try store.libraryTrashIDs().isEmpty)
        XCTAssertEqual(speaker.voiceIdentifier,id);XCTAssertEqual(person.speakerID,speaker.name);XCTAssertEqual(assignment.personID,person.id)
        XCTAssertFalse(try XCTUnwrap(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id)).isDeleted)
        try db.write {speaker.voiceIdentifier="irodori"}
        try store.setLibraryTrashed(realm:db,id:id,trashed:true)
        XCTAssertEqual(try store.libraryTrashIDs(),[id])
    }
    func testMissingCorruptAndIncompatibleAreDistinct() throws {
        let missing = try add(); let url = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: missing)?.voiceFile?.filePath)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(store.state(voiceIdentifier: missing, configuration: configuration), .missing)
        let corrupt = try add(); let badURL = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: corrupt)?.voiceFile?.filePath)
        try Data([0]).write(to: badURL)
        XCTAssertEqual(store.state(voiceIdentifier: corrupt, configuration: configuration), .corrupt)
        let different = try add(codec: String(repeating:"b",count:64))
        XCTAssertEqual(store.state(voiceIdentifier: different, configuration: configuration), .incompatible)
        let future = try add(minimum: "999.0.0")
        XCTAssertEqual(store.state(voiceIdentifier: future, configuration: configuration), .incompatible)
    }
    func testCopyRejectsSameUUIDDifferentImmutableContent() throws {
        let id = try add(); let destination = try realm(); try store.copy(realm: db, to: destination)
        let old = try XCTUnwrap(destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        try destination.write { old.contentSHA256 = String(repeating:"b",count:64) }
        XCTAssertThrowsError(try store.copy(realm: db, to: destination))
        XCTAssertEqual(old.contentSHA256,String(repeating:"b",count:64))
    }
    func testCopyPreservesDeletionTombstone() throws {
        let id = try add(); let destination = try realm(); try store.copy(realm: db, to: destination)
        let old = try XCTUnwrap(destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        try destination.write { old.isDeleted = true; old.updatedDate = .distantPast }
        try store.copy(realm: db, to: destination)
        XCTAssertTrue(old.isDeleted)
    }
    func testArchiveRoundtripAndCorruptArchiveRejection() throws {
        let id = try add(); let archive = root.appendingPathComponent("archive")
        try store.exportArchive(realm: db, destination: archive)
        let destination = try realm(); try store.restoreArchive(realm: destination, source: archive)
        XCTAssertEqual(try IrodoriVoiceAssetStore.record(XCTUnwrap(db.objects(RealmIrodoriVoiceAsset.self).first)), try IrodoriVoiceAssetStore.record(XCTUnwrap(destination.objects(RealmIrodoriVoiceAsset.self).first)))
        try Data([1]).write(to: archive.appendingPathComponent(id + ".voice.gguf"))
        let empty = try realm(); XCTAssertThrowsError(try store.restoreArchive(realm: empty, source: archive)); XCTAssertTrue(empty.isEmpty)
    }
    func testMalformedAndTruncatedGGUFNeverPublishesRow() throws {
        let url = root.appendingPathComponent("bad.gguf"); try gguf(voice:true).dropLast().write(to:url)
        XCTAssertThrowsError(try store.create(realm: db, displayName:"bad",voice:url)); XCTAssertTrue(db.isEmpty)
        try Data("GGUF".utf8).write(to:url)
        XCTAssertThrowsError(try IrodoriGGUF.read(url, voice:true))
    }
    func testContentChangeInvalidatesModelSignature() throws {
        let id = try add(); let before = try store.resolve(voiceIdentifier:id,configuration:configuration)
        var data = try Data(contentsOf:model); data.append(1); try data.write(to:model)
        let after = try store.resolve(voiceIdentifier:id,configuration:configuration)
        XCTAssertNotEqual(before.modelSHA256,after.modelSHA256); XCTAssertNotEqual(before.signature,after.signature)
        XCTAssertEqual(before.voiceSHA256,after.voiceSHA256)
    }
    func testLegacyConfigurationIsStillResolvedWithoutChangingSpeaker() throws {
        let voice = root.appendingPathComponent("legacy.wav"); try Data([1,2,3]).write(to:voice)
        let local = IrodoriConfiguration.directory.appendingPathComponent(UUID().uuidString + ".wav")
        try FileManager.default.copyItem(at:voice,to:local); defer { try? FileManager.default.removeItem(at:local) }
        var config = configuration!; config.reference = local.lastPathComponent
        XCTAssertEqual(try store.resolve(voiceIdentifier:"irodori",configuration:config).voice,local)
        XCTAssertEqual(try store.resolve(configuration:config).voice,local)
    }
    private actor Backend: VoicevoxSynthesisEngine {
        var seen: String?
        func synthesizeBlock(text:String,styleId:UInt32) async throws -> Data { XCTFail("voice identity lost"); return Data() }
        func synthesizeBlock(request:VoicevoxSynthesisScheduler.Request) async throws -> Data {
            let input = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier:request.voiceIdentifier)
            seen = input.voiceSHA256; return Data([7])
        }
        func voice() -> String? { seen }
    }
    @MainActor func testManualPersonAssignmentReachesSynthesisRequest() async throws {
        let id = try add(); let speaker = RealmSpeakerSetting(); speaker.name = "voice"
        let person = RealmManualDialoguePerson(); person.novelID = "synthetic"; person.speakerID = speaker.name
        let text = "「台詞」"; var assignment=ManualDialogueAssignment(); assignment.novelID = person.novelID; assignment.chapterNumber=1
        assignment.kind="person"; assignment.personID=person.id; assignment.contentHash=ManualDialogueDetector.hash(text); assignment.location=0; assignment.length=(text as NSString).length
        try db.write { db.add(speaker);db.add(person);try FixtureDialogue.insert(assignment,in:db) }
        try store.assign(realm:db,speakerID:speaker.name,assetID:id)
        let settings = ManualDialogueSettings.load(realm:db,novelID:person.novelID,cache:StoryTextClassifier.SpeakerSettingCache())
        let snapshot = settings.prepare(content:text,page:1,sections:[],fallback:SpeakerSetting(voiceIdentifier:"narrator"))
        let classified = StoryTextClassifier.CategorizeStoryText(content:text,withMoreSplitTargets:[],moreSplitMinimumLetterCount:3,defaultSpeaker:SpeakerSetting(voiceIdentifier:"narrator"),sectionConfigList:[],waitConfigList:[],indexedSpeechModArray:[:],manualSnapshot:snapshot)
        let block = try XCTUnwrap(classified.first); XCTAssertEqual(block.voiceIdentifier,id); XCTAssertEqual(block.type,"IRODORI")
        IrodoriVoiceAssetStore.shared.refresh(realm:db)
        let key = VoicevoxDiskCacheStore.key(text:block.speechText,styleId:IrodoriConfiguration.styleID,voiceIdentifier:block.voiceIdentifier)
        let backend=Backend(); let scheduler=VoicevoxSynthesisScheduler(engine:backend, storage:.init(peekMemory:{_ in nil},peekDisk:{_,_ in nil},isOnDisk:{_,_ in false},storeToMemory:{_,_ in},storeToDisk:{_,_,_ in},onUnobservedError:{_,_ in}))
        let result = try await scheduler.resultForPlayback(request:.init(key:key,text:block.speechText,styleId:IrodoriConfiguration.styleID,voiceIdentifier:block.voiceIdentifier))
        XCTAssertEqual(result,Data([7])); let seen=await backend.voice(); XCTAssertEqual(seen,db.objects(RealmIrodoriVoiceAsset.self).first?.contentSHA256)
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testOriginalPackageStaysLocalAndExplicitArchiveRoundtrips() throws {
        let source = root.appendingPathComponent("original.wav")
        try IrodoriRuntime.wav([Float](repeating: 0.1,count:480),rate:48000).write(to:source)
        let package = root.appendingPathComponent("package")
        _ = try IrodoriReferenceAudioStore.importAudio(source:source,destination:package)
        let voice = root.appendingPathComponent("voice.gguf"); try gguf(voice:true).write(to:voice)
        let id = try store.create(realm:db,displayName:"Recorded",voice:voice,originalPackage:package)
        let original = store.originalsDirectory.appendingPathComponent(id)
        XCTAssertTrue(FileManager.default.fileExists(atPath:package.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:original.path))
        let properties = Set(db.schema.objectSchema.first { $0.className == "RealmIrodoriVoiceAsset" }!.properties.map(\.name))
        XCTAssertFalse(properties.contains("originalPackage")); XCTAssertTrue(properties.contains("voiceFile"))
        let plain = root.appendingPathComponent("plain"); try store.exportArchive(realm:db,destination:plain)
        XCTAssertFalse(FileManager.default.fileExists(atPath:plain.appendingPathComponent(id + ".original").path))
        let full = root.appendingPathComponent("full"); try store.exportArchive(realm:db,destination:full,includeOriginals:true)
        let restored = IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("restored-originals"))
        let destination = try realm(); try restored.restoreArchive(realm:destination,source:full,includeOriginals:true)
        let wav = root.appendingPathComponent("restored.wav")
        _ = try IrodoriReferenceAudioStore.materialize(package:restored.originalsDirectory.appendingPathComponent(id),destination:wav)
        XCTAssertEqual(try Data(contentsOf:source),try Data(contentsOf:wav))
        try store.delete(realm:db,id:id)
        XCTAssertTrue(FileManager.default.fileExists(atPath:original.path))
    }
    func testAssetFallbackTriesStandardOnceWithoutChangingAssignment() throws {
        let id = try add(); let speaker = VoicevoxSpeaker(styleId:IrodoriConfiguration.styleID)
        speaker.irodoriVoiceIdentifier=id
        let standard = SpeakerSetting(voiceIdentifier:"unavailable-system-voice")
        XCTAssertTrue(speaker.makeFallbackSpeaker(standard:standard) is Speaker)
        XCTAssertEqual(speaker.irodoriVoiceIdentifier,id)
        let a=SystemVoiceSelection.Identity(engine:"IRODORI",identifier:id)
        let b=SystemVoiceSelection.Identity(engine:"IRODORI",identifier:UUID().uuidString.lowercased())
        XCTAssertTrue(SystemVoiceSelection.shouldTryStandard(requested:a,standard:b,alreadyTried:false){_ in true})
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:a,standard:a,alreadyTried:false){_ in true})
        XCTAssertFalse(SystemVoiceSelection.shouldTryStandard(requested:b,standard:a,alreadyTried:true){_ in true})
    }
    func testMalformedArchiveCannotEscapeUUIDDirectory() throws {
        let id = try add(); let archive = root.appendingPathComponent("bad-archive")
        try store.exportArchive(realm:db,destination:archive)
        let manifest=archive.appendingPathComponent("manifest.json")
        var json=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as? [String:Any])
        var rows=try XCTUnwrap(json["voices"] as? [[String:Any]]); rows[0]["id"]="../escape"; json["voices"]=rows
        try JSONSerialization.data(withJSONObject:json).write(to:manifest)
        let empty=try realm(); XCTAssertThrowsError(try store.restoreArchive(realm:empty,source:archive)); XCTAssertTrue(empty.isEmpty)
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:id))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testSchema23To24MigrationPreservesLegacySettingWithoutAutoAssets() throws {
        let url=root.appendingPathComponent("schema23.realm")
        let oldTypes: [Object.Type]=[RealmSpeakerSetting.self,CreamAsset.self,RealmManualDialoguePerson.self,RealmManualDialogueChapterAssignments.self]
        try autoreleasepool {
            let old = try Realm(configuration:.init(fileURL:url,schemaVersion:23,objectTypes:oldTypes))
            let speaker=RealmSpeakerSetting();speaker.name="legacy";speaker.type="IRODORI";speaker.voiceIdentifier="irodori"
            try old.write {old.add(speaker)}
        }
        let migrated=try Realm(configuration:.init(fileURL:url,schemaVersion:24,migrationBlock:{_,_ in},objectTypes:oldTypes+[RealmIrodoriVoiceAsset.self]))
        XCTAssertEqual(migrated.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"legacy")?.voiceIdentifier,"irodori")
        XCTAssertTrue(migrated.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    func testPrefetchedLeadCarriesEachVoiceUUID() throws {
        let a=try add(),b=try add(1)
        let blocks=[a,b].map { id in CombinedSpeechBlock(block:SpeechBlockInfo(speechText:"Same",displayText:"Same",voiceIdentifier:id,locale:"ja-JP",pitch:1,rate:1,volume:1,delay:0,isMod:false,type:"IRODORI")) }
        var identifiers:[String?]=[]
        let seconds=SpeechBlockSpeaker.contiguousPrefetchedLeadSeconds(blocks:blocks,fromIndex:0) { _,_,identifier in
            identifiers.append(identifier);return identifier == a ? VoicevoxAudioFormat.wavHeaderByteCount+Int(VoicevoxAudioFormat.sampleRate * VoicevoxAudioFormat.bytesPerFrame) : nil
        }
        XCTAssertEqual(identifiers,[a,b]);XCTAssertEqual(seconds,1,accuracy:0.001)
    }
}

extension IrodoriVoiceAssetStoreTest {
    private func withBackupRealm<T>(_ realm: Realm, _ operation: () throws -> T) rethrows -> T {
        try RealmUtil.withTemporaryRealmForTesting(configuration: realm.configuration, operation: operation)
    }
    private func fullRealm() throws -> Realm {
        try Realm(configuration: .init(inMemoryIdentifier: UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
    }
    private func backupFixture(original: Bool = true) throws -> (id: String, speaker: String, novels: [String], text: String) {
        db = try fullRealm(); store = .shared
        _ = try NovelSpeakerUtility.repairRequiredSettings(realm: db)
        let voice = root.appendingPathComponent("backup.voice.gguf"); try gguf(voice: true).write(to: voice)
        var package: URL?
        if original {
            let wav = root.appendingPathComponent("original.wav")
            try IrodoriRuntime.wav([Float](repeating: 0.1, count: 480), rate: 48000).write(to: wav)
            package = root.appendingPathComponent("original-package")
            _ = try IrodoriReferenceAudioStore.importAudio(source: wav, destination: package!)
        }
        let id = try store.create(realm: db, displayName: "Synthetic backup voice", voice: voice, originalPackage: package)
        let name = "backup-speaker-" + UUID().uuidString
        let novels = ["user-" + UUID().uuidString, "https://example.invalid/" + UUID().uuidString]
        let text = "前。「架空の台詞です。」後。"
        try db.write {
            let speaker = RealmSpeakerSetting(); speaker.name = name; speaker.displayName = "改名した発話設定"; speaker.irodoriFallbackVoiceIdentifier = "fixture-system-fallback"; speaker.type = "IRODORI"; speaker.voiceIdentifier = id; db.add(speaker)
            for (index, novelID) in novels.enumerated() {
                let novel = RealmNovel(); novel.novelID = novelID; novel.type = index == 0 ? .UserCreated : .URL
                novel.title = "Synthetic backup"; novel.defaultSpeakerID = name
                novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                db.add(novel)
                RealmStoryBulk.SetStoryWith(realm: db, story: Story(url: "", subtitle: "", content: text, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                let person = RealmManualDialoguePerson(); person.novelID = novelID; person.name = "架空人物"; person.speakerID = name; db.add(person)
                let range = ManualDialogueDetector.candidates(text)[0].range
                var assignment=ManualDialogueAssignment(); assignment.novelID = novelID; assignment.chapterNumber = 1
                assignment.contentHash = ManualDialogueDetector.hash(text); assignment.location = range.location; assignment.length = range.length
                assignment.kind = "person"; assignment.personID = person.id; try FixtureDialogue.insert(assignment,in:db)
            }
        }
        for bulk in db.objects(RealmStoryBulk.self) { if let url = bulk.storyListAsset?.filePath { creamFiles.append(url) } }
        return (id, name, novels, text)
    }
    private func backupZip(full: Bool) throws -> URL {
        let generated=try withBackupRealm(db) {
            try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(withAllStoryContent: full, progress: nil))
        }
        XCTAssertEqual(generated.pathExtension,"novelspeaker-backup-zip")
        return generated
    }
    private func unpack(_ zip: URL) throws -> (URL, [String: Any]) {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(SSZipArchive.unzipFile(atPath: zip.path, toDestination: folder.path))
        return (folder, try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("backup_data.json"))) as? [String: Any]))
    }
    private func removeVoiceFiles(_ id: String) throws {
        if let file = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.voiceFile?.filePath {
            creamFiles.append(file); try FileManager.default.removeItem(at: file)
        }
        let original = store.originalsDirectory.appendingPathComponent(id)
        if FileManager.default.fileExists(atPath: original.path) { try FileManager.default.removeItem(at: original) }
    }
    private func checkReferences(_ realm: Realm, fixture: (id: String, speaker: String, novels: [String], text: String), classify: Bool = true) throws {
        XCTAssertEqual(realm.objects(RealmManualDialoguePerson.self).count, 2)
        XCTAssertEqual(fixture.novels.flatMap{FixtureDialogue.rows(realm,$0)}.count, 2)
        XCTAssertEqual(realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: fixture.speaker)?.voiceIdentifier, fixture.id)
        XCTAssertEqual(realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: fixture.speaker)?.irodoriFallbackVoiceIdentifier, "fixture-system-fallback")
        for novel in fixture.novels where classify {
            let settings = ManualDialogueSettings.load(realm: realm, novelID: novel, cache: StoryTextClassifier.SpeakerSettingCache())
            let snapshot = settings.prepare(content: fixture.text, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "narrator"))
            XCTAssertEqual(snapshot?.intervals.first?.speaker.voiceIdentifier, fixture.id)
            XCTAssertEqual(snapshot?.intervals.first?.speaker.fallbackVoiceIdentifier, "fixture-system-fallback")
        }
    }
    func testDisplayNamesProductionBackupRestoresStandardAndAllReferenceKinds() throws {
        let fixture=try backupFixture(original:false)
        let standard=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:db)?.defaultSpeakerWith(realm:db))
        let savedStandard=standard.name
        try db.write {
            standard.displayName="改名済みの標準"
            db.object(ofType:RealmNovel.self,forPrimaryKey:fixture.novels[0])!.defaultSpeakerID=savedStandard
            db.objects(RealmManualDialoguePerson.self).first!.speakerID=savedStandard
            var assignment=try XCTUnwrap(FixtureDialogue.rows(db,fixture.novels[0]).first);assignment.kind="speaker";assignment.personID="";assignment.speakerID=savedStandard;try FixtureDialogue.insert(assignment,in:db)
            let section=RealmSpeechSectionConfig();section.name="標準話者の会話設定";section.speakerID=savedStandard;section.targetNovelIDArray.append(RealmSpeechSectionConfig.anyTarget);db.add(section)
        }
        let zip=try backupZip(full:false);defer {try? FileManager.default.removeItem(at:zip)}
        let (folder,json)=try unpack(zip)
        let speakers=try XCTUnwrap(json["speaker_setting"] as? [[String:Any]])
        XCTAssertEqual(speakers.first {$0["name"] as? String == fixture.speaker}?["displayName"] as? String,"改名した発話設定")
        XCTAssertEqual(speakers.first {$0["name"] as? String == savedStandard}?["displayName"] as? String,"改名済みの標準")
        for legacy in [false,true] {
            let target=try fullRealm();try NovelSpeakerUtility.repairRequiredSettings(realm:target)
            let current=try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm:target)?.defaultSpeakerWith(realm:target));XCTAssertNotEqual(current.name,savedStandard)
            var data=json
            if legacy {
                data.removeValue(forKey:IrodoriVoiceAssetStore.backupKey)
                data["speaker_setting"]=speakers.map { row -> [String:Any] in var row=row;row.removeValue(forKey:"displayName");return row }
                data["bookshelf"]=(json["bookshelf"] as? [[String:Any]] ?? []).map { ["novelID":$0["novelID"]!,"type":$0["type"]!,"defaultSpeakerID":$0["defaultSpeakerID"]!] }
            }
            let ok=withBackupRealm(target) {
                legacy ? NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary:data as NSDictionary,progressUpdate:{_ in},extractedDirectory:folder) : NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary:data as NSDictionary,progressUpdate:{_ in},extractedDirectory:folder)
            }
            XCTAssertTrue(ok)
            XCTAssertEqual(target.object(ofType:RealmNovel.self,forPrimaryKey:fixture.novels[0])?.defaultSpeakerID,current.name)
            XCTAssertEqual(target.object(ofType:RealmNovel.self,forPrimaryKey:fixture.novels[1])?.defaultSpeakerID,fixture.speaker)
            XCTAssertEqual(target.objects(RealmSpeechSectionConfig.self).first?.speakerID,current.name)
            XCTAssertTrue(target.objects(RealmManualDialoguePerson.self).contains {$0.speakerID == current.name})
            XCTAssertTrue(fixture.novels.flatMap{FixtureDialogue.rows(target,$0)}.contains {$0.kind == "speaker" && $0.speakerID == current.name})
            let restored=try XCTUnwrap(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:fixture.speaker))
            XCTAssertEqual(restored.voiceIdentifier,fixture.id)
            XCTAssertEqual(restored.displayTitle,legacy ? fixture.speaker : "改名した発話設定")
            XCTAssertEqual(current.displayTitle,legacy ? "標準" : "改名済みの標準")
            XCTAssertNil(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:savedStandard))
        }
    }
    func testFullProductionBackupRoundtripIncludesOriginalsWithoutModel() throws {
        let fixture = try backupFixture()
        let row = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fixture.id))
        var compatibility = try IrodoriVoiceAssetStore.record(row).compatibility
        compatibility.generationRecipe = recipeFixture()
        try db.write { row.compatibilityJSON = String(decoding: try JSONEncoder().encode(compatibility), as: UTF8.self) }
        let zip = try backupZip(full: true)
        defer { try? FileManager.default.removeItem(at: zip) }
        let (folder, json) = try unpack(zip)
        let assetFolder = folder.appendingPathComponent(IrodoriVoiceAssetStore.backupFolder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetFolder.appendingPathComponent(fixture.id + ".original/manifest.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(model.lastPathComponent).path))
        XCTAssertEqual((json[IrodoriVoiceAssetStore.backupKey] as? [String: Any])?["includes_originals"] as? Bool, true)
        try removeVoiceFiles(fixture.id)
        let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target)
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        let restored = withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url: zip, progressUpdate: { _ in }, voiceWarnings: { result = $0 }) }
        XCTAssertTrue(restored); XCTAssertTrue(result.warnings.isEmpty); XCTAssertEqual(result.restoredCount, 1)
        try checkReferences(target, fixture: fixture)
        XCTAssertEqual(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:fixture.speaker)?.displayName,"改名した発話設定")
        for novel in fixture.novels { XCTAssertEqual(RealmStoryBulk.SearchStoryWith(realm: target, novelID: novel, chapterNumber: 1)?.content, fixture.text) }
        let output = root.appendingPathComponent("restored-original.wav")
        _ = try IrodoriReferenceAudioStore.materialize(package: store.originalsDirectory.appendingPathComponent(fixture.id), destination: output)
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: root.appendingPathComponent("original.wav")))
        XCTAssertEqual(try store.resolve(voiceIdentifier: fixture.id, configuration: configuration).voiceSHA256, target.objects(RealmIrodoriVoiceAsset.self).first?.contentSHA256)
        XCTAssertEqual(try recipe(target, fixture.id), recipeFixture())
        db = target
    }
    func testLightProductionBackupPreservesAllPeopleAssignmentsAndVoice() throws {
        let fixture = try backupFixture()
        let row = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fixture.id))
        var compatibility = try IrodoriVoiceAssetStore.record(row).compatibility
        compatibility.generationRecipe = recipeFixture()
        try db.write { row.compatibilityJSON = String(decoding: try JSONEncoder().encode(compatibility), as: UTF8.self) }
        let zip = try backupZip(full: false)
        defer { try? FileManager.default.removeItem(at: zip) }
        let (folder, json) = try unpack(zip)
        let assetFolder = folder.appendingPathComponent(IrodoriVoiceAssetStore.backupFolder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assetFolder.appendingPathComponent(fixture.id + ".voice.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: assetFolder.appendingPathComponent(fixture.id + ".original").path))
        let manual = try XCTUnwrap(json["manual_dialogue"] as? [String: Any])
        XCTAssertEqual((manual["people"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((manual["chapterAssignments"] as? [[String: Any]])?.count, 2)
        let books = try XCTUnwrap(json["bookshelf"] as? [[String: Any]])
        XCTAssertNotNil(books.first { $0["novelID"] as? String == fixture.novels[0] }?["storys"])
        XCTAssertNil(books.first { $0["novelID"] as? String == fixture.novels[1] }?["storys"])
        try removeVoiceFiles(fixture.id)
        let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target)
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        let legacyName=root.appendingPathComponent("existing.novelspeaker-backup+zip")
        try FileManager.default.copyItem(at:zip,to:legacyName)
        XCTAssertEqual(NovelSpeakerUtility.BackupFileKind(url:legacyName),.archive)
        XCTAssertTrue(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url: legacyName, progressUpdate: { _ in }, voiceWarnings: { result = $0 }) })
        XCTAssertFalse(store.hasOriginal(voiceID: fixture.id))
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(result.message.isEmpty)
        try checkReferences(target, fixture: fixture)
        XCTAssertEqual(target.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:fixture.speaker)?.displayName,"改名した発話設定")
        XCTAssertEqual(try recipe(target, fixture.id), recipeFixture())
        db = target
    }
    func testLegacyBackupWithoutVoiceExtensionStillRestoresSettingsAndDialogue() throws {
        let fixture = try backupFixture(original: false); let zip = try backupZip(full: false)
        defer { try? FileManager.default.removeItem(at: zip) }
        let (folder, data) = try unpack(zip); var legacy = data; legacy.removeValue(forKey: IrodoriVoiceAssetStore.backupKey)
        legacy["data_version"] = "2.0.0"
        // Version 2.0 uses the old story format; this fixture checks only settings and references.
        legacy["bookshelf"] = []
        let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target)
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        XCTAssertTrue(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary: legacy as NSDictionary, progressUpdate: { _ in }, extractedDirectory: folder, voiceWarnings: { result = $0 }) })
        XCTAssertEqual(result.restoredCount, 0); XCTAssertTrue(result.warnings.isEmpty)
        try checkReferences(target, fixture: fixture)
        XCTAssertTrue(target.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    func testMissingVoiceWarnsEvenWithoutOriginalAndKeepsUUID() throws {
        let fixture = try backupFixture(original: false); let folder = root.appendingPathComponent("missing-backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info = try store.exportBackup(realm: db, directory: folder, includeOriginals: true)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(IrodoriVoiceAssetStore.backupFolder).appendingPathComponent(fixture.id + ".voice.gguf"))
        try removeVoiceFiles(fixture.id)
        let target = try fullRealm()
        let result = try store.restoreBackup(realm: target, dictionary: [IrodoriVoiceAssetStore.backupKey: info] as NSDictionary, directory: folder, configuration: configuration)
        XCTAssertEqual(result.warnings, [.init(assetID: fixture.id, code: "missing")])
        XCTAssertFalse(store.hasOriginal(voiceID: fixture.id))
        XCTAssertNotNil(target.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fixture.id))
        db = target
    }
    func testIncompatibleRestoreKeepsAssetAndReturnsWarning() throws {
        let fixture = try backupFixture(original: false); let folder = root.appendingPathComponent("incompatible-backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info = try store.exportBackup(realm: db, directory: folder, includeOriginals: false)
        try gguf(voice: false, codec: String(repeating: "b", count: 64)).write(to: model)
        let target = try fullRealm()
        let result = try store.restoreBackup(realm: target, dictionary: [IrodoriVoiceAssetStore.backupKey: info] as NSDictionary, directory: folder, configuration: configuration)
        XCTAssertTrue(result.warnings.contains(.init(assetID: fixture.id, code: "incompatible")))
        XCTAssertNotNil(target.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fixture.id)); db = target
    }
    func testConflictingUUIDAbortsBeforeSpeakerSettingsChange() throws {
        let fixture = try backupFixture(original: false); let zip = try backupZip(full: false)
        defer { try? FileManager.default.removeItem(at: zip) }
        let target = try fullRealm()
        let source = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fixture.id))
        let existing = RealmIrodoriVoiceAsset()
        existing.id = source.id; existing.displayName = "Existing local voice"; existing.compatibilityJSON = source.compatibilityJSON
        let existingURL = try XCTUnwrap(source.voiceFile?.filePath)
        let differentBytes = gguf(voice: true, sample: 9)
        try differentBytes.write(to: existingURL)
        existing.contentSHA256 = IrodoriVoiceAssetStore.digest(differentBytes)
        existing.voiceFile = CreamAsset.create(object: existing, propName: "voiceFile", url: existingURL, shouldOverwrite: false)
        let speaker = RealmSpeakerSetting(); speaker.name = fixture.speaker; speaker.voiceIdentifier = "preserve-existing"
        try target.write { target.add(existing); target.add(speaker) }
        let voice = try XCTUnwrap(db.objects(RealmIrodoriVoiceAsset.self).first?.voiceFile?.filePath)
        let originalBytes = try Data(contentsOf: voice)
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        XCTAssertFalse(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url: zip, progressUpdate: { _ in }, voiceWarnings: { result = $0 }) })
        XCTAssertEqual(speaker.voiceIdentifier, "preserve-existing")
        XCTAssertEqual(existing.contentSHA256, IrodoriVoiceAssetStore.digest(differentBytes))
        XCTAssertEqual(try Data(contentsOf: voice), originalBytes)
        XCTAssertTrue(result.warnings.contains { $0.code == "immutable" })
    }
    func testMultiAssetCorruptRestorePublishesNothingAndRemovesNewCopies() throws {
        let first = try add(), second = try add(1); let archive = root.appendingPathComponent("atomic-archive")
        let original = store.originalsDirectory.appendingPathComponent(first)
        let wav = root.appendingPathComponent("atomic.wav")
        try IrodoriRuntime.wav([Float](repeating: 0.1, count: 480), rate: 48000).write(to: wav)
        _ = try IrodoriReferenceAudioStore.importAudio(source: wav, destination: original)
        try store.exportArchive(realm: db, destination: archive, includeOriginals: true)
        try FileManager.default.removeItem(at: original)
        let secondFile = archive.appendingPathComponent(second + ".voice.gguf")
        try Data([0]).write(to: secondFile)
        let firstFile = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: first)?.voiceFile?.filePath)
        try FileManager.default.removeItem(at: firstFile)
        let target = try realm()
        XCTAssertThrowsError(try store.restoreArchive(realm: target, source: archive, includeOriginals: true))
        XCTAssertTrue(target.isEmpty); XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
    }
    func testMissingArchiveFolderFailsBeforeAnySettingsAreChanged() throws {
        let target = try fullRealm(); let speaker = RealmSpeakerSetting(); speaker.name = "keep"; speaker.voiceIdentifier = "old"
        try target.write { target.add(speaker) }
        let json: NSDictionary = ["data_version": "2.1.0", IrodoriVoiceAssetStore.backupKey: ["version": 1, "folder": IrodoriVoiceAssetStore.backupFolder, "includes_originals": true], "speaker_setting": [["name": "keep", "type": "IRODORI", "voiceIdentifier": "different", "locale": "ja-JP"]]]
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        XCTAssertFalse(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary: json, progressUpdate: { _ in }, extractedDirectory: root, voiceWarnings: { result = $0 }) })
        XCTAssertEqual(speaker.voiceIdentifier, "old"); XCTAssertFalse(result.warnings.isEmpty)
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testLegacy21FullBackupWithoutVoiceExtensionRestoresStoriesAndLegacyIrodori() throws {
        let fixture = try backupFixture(original: false); let zip = try backupZip(full: true)
        defer { try? FileManager.default.removeItem(at: zip) }
        let (folder, data) = try unpack(zip); var legacy = data
        legacy.removeValue(forKey: IrodoriVoiceAssetStore.backupKey)
        var speakers = try XCTUnwrap(legacy["speaker_setting"] as? [[String: Any]])
        for index in speakers.indices where speakers[index]["name"] as? String == fixture.speaker { speakers[index]["voiceIdentifier"] = "irodori" }
        legacy["speaker_setting"] = speakers
        let json = folder.appendingPathComponent("backup_data.json")
        try JSONSerialization.data(withJSONObject: legacy).write(to: json)
        let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target)
        var result = IrodoriVoiceAssetStore.BackupResult.empty
        XCTAssertTrue(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_JSONType(url: json, progressUpdate: { _ in }, extractedDirectory: folder, voiceWarnings: { result = $0 }) })
        XCTAssertTrue(result.warnings.isEmpty); XCTAssertTrue(target.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        try checkReferences(target, fixture: ("irodori", fixture.speaker, fixture.novels, fixture.text), classify: false)
        for person in target.objects(RealmManualDialoguePerson.self) { XCTAssertEqual(person.speakerID, fixture.speaker) }
        // Legacy global Irodori was never a supported manual-assignment voice; retain that behavior.
        let settings = ManualDialogueSettings.load(realm: target, novelID: fixture.novels[0], cache: StoryTextClassifier.SpeakerSettingCache())
        XCTAssertNil(settings.prepare(content: fixture.text, page: 1, sections: [], fallback: SpeakerSetting(voiceIdentifier: "narrator")))
        for novel in fixture.novels { XCTAssertEqual(RealmStoryBulk.SearchStoryWith(realm: target, novelID: novel, chapterNumber: 1)?.content, fixture.text) }
        // Keep the source realm for cleanup of the synthetic UUID's file.
        for bulk in target.objects(RealmStoryBulk.self) { if let url = bulk.storyListAsset?.filePath { creamFiles.append(url) } }
    }
    func testCorruptExistingOriginalIsWarnedAndNeverOverwritten() throws {
        let fixture = try backupFixture(original: false)
        let folder = root.appendingPathComponent("original-warning-backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let info = try store.exportBackup(realm: db, directory: folder, includeOriginals: false)
        let original = store.originalsDirectory.appendingPathComponent(fixture.id)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        let damaged = Data("invalid original manifest".utf8)
        try damaged.write(to: original.appendingPathComponent("manifest.json"))
        let target = try fullRealm()
        let result = try store.restoreBackup(realm: target, dictionary: [IrodoriVoiceAssetStore.backupKey: info] as NSDictionary, directory: folder, configuration: configuration)
        XCTAssertTrue(result.warnings.contains(.init(assetID: fixture.id, code: "original_corrupt")))
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent("manifest.json")), damaged)
        db = target
    }
}


extension IrodoriVoiceAssetStoreTest {
    func testExportRejectsMetadataDriftWithoutPublishingArchive() throws {
        let id = try add()
        let object = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(object.compatibilityJSON.utf8)) as? [String: Any])
        metadata["codecSHA256"] = String(repeating: "b", count: 64)
        let changed = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: metadata), encoding: .utf8))
        try db.write { object.compatibilityJSON = changed }
        let archive = root.appendingPathComponent("metadata-drift")
        XCTAssertThrowsError(try store.exportArchive(realm: db, destination: archive))
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertEqual(object.compatibilityJSON, changed)
    }
    func testRealmCopyCollisionLeavesExistingSpeakerReferenceUntouched() throws {
        let id = try add(); let destination = try realm()
        try store.copy(realm: db, to: destination)
        let sourceSpeaker = RealmSpeakerSetting(); sourceSpeaker.name = "collision-speaker"; sourceSpeaker.type = "IRODORI"; sourceSpeaker.voiceIdentifier = id
        try db.write { db.add(sourceSpeaker) }
        let retained = RealmSpeakerSetting(); retained.name = sourceSpeaker.name; retained.voiceIdentifier = "existing-system-voice"
        let old = try XCTUnwrap(destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        try destination.write { destination.add(retained); old.contentSHA256 = String(repeating: "b", count: 64) }
        XCTAssertThrowsError(try RealmToRealmCopyTool.DoCopy(from: db, to: destination, progress: { _ in }))
        XCTAssertEqual(retained.voiceIdentifier, "existing-system-voice")
    }
    func testCoherentCloudReplacementIsRejectedAcrossStoreRestart() throws {
        let id = try add()
        let object = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        let file = try XCTUnwrap(object.voiceFile?.filePath)
        let replacement = gguf(voice: true, sample: 1)
        try replacement.write(to: file, options: .atomic)
        try db.write { object.contentSHA256 = IrodoriVoiceAssetStore.digest(replacement) }
        store.refresh(realm: db)
        XCTAssertEqual(store.state(voiceIdentifier: id, configuration: configuration), .conflict)
        let restarted = IrodoriVoiceAssetStore(originalsDirectory: store.originalsDirectory)
        restarted.refresh(realm: db)
        XCTAssertEqual(restarted.state(voiceIdentifier: id, configuration: configuration), .conflict)
        let speaker = RealmSpeakerSetting(); speaker.name = "keep-original"; speaker.voiceIdentifier = "existing"
        try db.write { db.add(speaker) }
        XCTAssertThrowsError(try restarted.assign(realm: db, speakerID: speaker.name, assetID: id))
        XCTAssertEqual(speaker.voiceIdentifier, "existing")
    }

}

extension IrodoriVoiceAssetStoreTest {
    func testPermanentDeleteRemovesOnlyOwnedFilesAndRetainsTombstone() throws {
        let a = try add(), b = try add()
        let aURL = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: a)?.voiceFile?.filePath)
        let bURL = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: b)?.voiceFile?.filePath)
        let original = store.originalsDirectory.appendingPathComponent(a)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("fixture original".utf8).write(to: original.appendingPathComponent("original.wav"))
        try store.setLibraryTrashed(realm: db, id: a, trashed: true)
        try store.permanentlyDelete(realm: db, id: a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: aURL.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bURL.path))
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: a))
        XCTAssertTrue(try store.deletedVoiceIDs().contains(a))
        XCTAssertThrowsError(try store.beginUse(a))
        try store.permanentlyDelete(realm: db, id: a) // idempotent retry
        let reopened = IrodoriVoiceAssetStore(originalsDirectory: store.originalsDirectory)
        XCTAssertTrue(try reopened.deletedVoiceIDs().contains(a))
    }
    func testPermanentDeleteRejectsAssignmentAndActiveLease() throws {
        let id = try add()
        let speaker = RealmSpeakerSetting(); speaker.name = "fixture-speaker"; speaker.voiceIdentifier = id
        try db.write { db.add(speaker) }
        XCTAssertThrowsError(try store.permanentlyDelete(realm: db, id: id))
        XCTAssertFalse(try store.deletedVoiceIDs().contains(id))
        try db.write { speaker.voiceIdentifier = "irodori" }
        var lease = try store.beginUse(id)
        XCTAssertThrowsError(try store.permanentlyDelete(realm: db, id: id))
        withExtendedLifetime(lease) {}; lease = nil
        try store.permanentlyDelete(realm: db, id: id)
    }
    func testRemoteDeletionDefersFilesUntilUseEndsAndCannotResurrect() throws {
        let id = try add()
        let url = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.voiceFile?.filePath)
        let oldRecord = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)).record
        var lease = try store.beginUse(id)
        try store.receiveRemoteDeletion(realm: db, id: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)); XCTAssertThrowsError(try store.beginUse(id))
        withExtendedLifetime(lease) {}; lease = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try store.receiveCloudVoice(realm: db, record: oldRecord)
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let sync = IrodoriVoiceSyncObject(configuration: db.configuration, store: store)
        var deletes = Set<String>(); var writes = 0
        sync.pipeToEngine = { records, ids in writes += records.count; deletes.formUnion(ids.map(\.recordName)) }
        sync.cleanUp(); sync.pushLocalObjectsToCloudKit()
        XCTAssertTrue(deletes.contains(id)); XCTAssertEqual(writes, 0)
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
    }
    func testPermanentDeleteRejectsSymlinkAndSharedFileReference() throws {
        let id = try add(), other = try add()
        let a = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)!, b = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: other)!
        let oldB = b.voiceFile
        try db.write { b.voiceFile = a.voiceFile }
        XCTAssertThrowsError(try store.permanentlyDelete(realm: db, id: id))
        try db.write { b.voiceFile = oldB }
        let original = store.originalsDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: store.originalsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: root)
        XCTAssertThrowsError(try store.permanentlyDelete(realm: db, id: id))
        XCTAssertFalse(try store.deletedVoiceIDs().contains(id))
        try FileManager.default.removeItem(at: original)
    }
    func testDeletedVoiceCannotReturnFromOldArchive() throws {
        let id = try add()
        let archive = root.appendingPathComponent("before-delete")
        try store.exportArchive(realm: db, destination: archive)
        try store.permanentlyDelete(realm: db, id: id)
        try store.restoreArchive(realm: db, source: archive)
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        XCTAssertTrue(try store.deletedVoiceIDs().contains(id))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testRemoteDeletionCleanupFailureIsRetryableAndOldSyncCannotRevive() throws {
        let id = try add()
        let object = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)!
        let url = try XCTUnwrap(object.voiceFile?.filePath)
        var lease = try store.beginUse(id)
        try store.receiveRemoteDeletion(realm: db, id: id)
        let original = store.originalsDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: store.originalsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: root)
        withExtendedLifetime(lease) {}; lease = nil
        XCTAssertTrue(try store.deletedVoiceIDs().contains(id)); XCTAssertTrue(object.isDeleted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertThrowsError(try store.reconcileDeletions(realm: db))
        try FileManager.default.removeItem(at: original)
        try store.reconcileDeletions(realm: db)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
    func testCloudVoiceAdapterImportsKnownFieldsAndRejectsFutureResurrection() throws {
        let id = try add()
        let original = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)!
        let cloud = original.record
        let destination = try realm()
        try store.receiveCloudVoice(realm: destination, record: cloud)
        let receivedFile = destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.voiceFile
        try store.receiveCloudVoice(realm: destination, record: cloud)
        XCTAssertTrue(receivedFile?.isSameObject(as: destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)!.voiceFile!) == true)
        XCTAssertEqual(destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.displayName, original.displayName)
        try store.receiveRemoteDeletion(realm: destination, id: id)
        cloud["updatedDate"] = Date.distantFuture as NSDate
        try store.receiveCloudVoice(realm: destination, record: cloud)
        XCTAssertNil(destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testSingleVoiceExportRoundTripExcludesOthersAndOriginalByDefault() throws {
        let a = try add(), other = try add(1)
        try store.rename(realm: db, id: a, displayName: "../unsafe voice name")
        let output = try store.exportVoice(realm: db, voiceID: a, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        XCTAssertEqual(output.archive.lastPathComponent, "IrodoriVoice-unsafe-voice-name-" + a + ".novelspeaker-voice+zip")
        let extracted = root.appendingPathComponent("single-export")
        XCTAssertTrue(SSZipArchive.unzipFile(atPath: output.archive.path, toDestination: extracted.path))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: extracted.appendingPathComponent("manifest.json"))) as? [String:Any])
        let voices = try XCTUnwrap(manifest["voices"] as? [[String:Any]])
        XCTAssertEqual(voices.count, 1); XCTAssertEqual(voices[0]["id"] as? String, a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.appendingPathComponent(other + ".voice.gguf").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extracted.appendingPathComponent(a + ".original").path))
        let target = try realm(), targetStore = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("restored-originals"))
        XCTAssertEqual(try targetStore.importSharedVoice(realm: target, source: output.archive), a)
        XCTAssertEqual(target.objects(RealmIrodoriVoiceAsset.self).count, 1)
        XCTAssertEqual(target.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: a)?.displayName, "../unsafe voice name")
        XCTAssertFalse(targetStore.hasOriginal(voiceID: a))
    }
    func testSingleVoiceExportOriginalChoiceAndRightsMetadataRoundTrip() throws {
        let wav = root.appendingPathComponent("private-person-original-filename.wav")
        try IrodoriRuntime.referenceWav([Float](repeating: 0.1, count: 4800), rate: 48000).write(to: wav)
        let package = root.appendingPathComponent("original-input")
        _ = try IrodoriReferenceAudioStore.importAudio(source: wav, destination: package)
        let voice = root.appendingPathComponent("voice.gguf"); try gguf(voice: true).write(to: voice)
        let id = try store.create(realm: db, displayName: "Synthetic original", voice: voice, originalPackage: package)
        for include in [false, true] {
            let output = try store.exportVoice(realm: db, voiceID: id, includeOriginal: include)
            defer { try? FileManager.default.removeItem(at: output.directory) }
            let extracted = root.appendingPathComponent(UUID().uuidString)
            XCTAssertTrue(SSZipArchive.unzipFile(atPath: output.archive.path, toDestination: extracted.path))
            let paths = FileManager.default.enumerator(atPath: extracted.path)!.allObjects as! [String]
            XCTAssertFalse(paths.joined().contains(wav.lastPathComponent))
            XCTAssertEqual(paths.contains(id + ".reference.wav"), include)
            XCTAssertFalse(paths.contains(id + ".original/manifest.json"))
            if include { XCTAssertEqual(try IrodoriReferenceAudioStore.waveDuration(extracted.appendingPathComponent(id + ".reference.wav")), 0.1, accuracy: 0.001) }
            let info = extracted.appendingPathComponent("sharing-info.json")
            var dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: info)) as? [String:Any])
            XCTAssertEqual(dictionary["rightsStatus"] as? String, "not-recorded")
            dictionary["source"] = "https://example.invalid/fixture-source"
            dictionary["usageTerms"] = "Fixture terms only; no implied permission"
            try JSONSerialization.data(withJSONObject: dictionary).write(to: info)
            let repacked = root.appendingPathComponent(UUID().uuidString + ".zip")
            XCTAssertTrue(SSZipArchive.createZipFile(atPath: repacked.path, withContentsOfDirectory: extracted.path))
            let target = try realm(), targetStore = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent(UUID().uuidString))
            _ = try targetStore.importSharedVoice(realm: target, source: repacked)
            XCTAssertEqual(targetStore.hasOriginal(voiceID: id), include)
            let again = try targetStore.exportVoice(realm: target, voiceID: id, includeOriginal: include)
            defer { try? FileManager.default.removeItem(at: again.directory) }
            let final = root.appendingPathComponent(UUID().uuidString)
            XCTAssertTrue(SSZipArchive.unzipFile(atPath: again.archive.path, toDestination: final.path))
            let retained = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: final.appendingPathComponent("sharing-info.json"))) as? [String:Any])
            XCTAssertEqual(retained["usageTerms"] as? String, dictionary["usageTerms"] as? String)
        }
    }
    func testSingleVoiceExportRejectsMissingDeletedOrUnavailableOriginal() throws {
        let id = try add()
        XCTAssertThrowsError(try store.exportVoice(realm: db, voiceID: id, includeOriginal: true))
        let original = try store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: original.directory) }
        try store.permanentlyDelete(realm: db, id: id)
        XCTAssertThrowsError(try store.exportVoice(realm: db, voiceID: id, includeOriginal: false))
        let fresh = try store.importSharedVoice(realm: db, source: original.archive)
        XCTAssertNotEqual(fresh, id); XCTAssertNotNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fresh))
        XCTAssertTrue(try store.deletedVoiceIDs().contains(id))
        let missing = try add(2)
        try FileManager.default.removeItem(at: db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: missing)!.voiceFile!.filePath)
        XCTAssertThrowsError(try store.exportVoice(realm: db, voiceID: missing, includeOriginal: false))
    }
    func testSingleVoiceImportRejectsZipTraversalAndUnexpectedFilesBeforePublishing() throws {
        let input = root.appendingPathComponent("input.txt"); try Data("fixture".utf8).write(to: input)
        for name in ["../escape.txt", "/absolute.txt", "unexpected.txt"] {
            let zip = root.appendingPathComponent(UUID().uuidString + ".zip")
            let writer = SSZipArchive(path: zip.path); XCTAssertTrue(writer.open())
            XCTAssertTrue(writer.writeFile(atPath: input.path, withFileName: "manifest.json", withPassword: nil))
            XCTAssertTrue(writer.writeFile(atPath: input.path, withFileName: name, withPassword: nil)); XCTAssertTrue(writer.close())
            let target = try realm()
            XCTAssertThrowsError(try store.importSharedVoice(realm: target, source: zip))
            XCTAssertEqual(target.objects(RealmIrodoriVoiceAsset.self).count, 0)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testSharedZipRejectsDuplicateNamesSymlinkAndOversizedZIP64BeforeExtraction() throws {
        let input = root.appendingPathComponent("payload"); try Data("fixture".utf8).write(to: input)
        for symlink in [false, true] {
            let zip = root.appendingPathComponent(UUID().uuidString + ".zip")
            // Use a separate fixed destination so the writer can be read after close.
            let archive = SSZipArchive(path: zip.path)
            XCTAssertTrue(archive.open())
            XCTAssertTrue(archive.writeFile(atPath: input.path, withFileName: "manifest.json", withPassword: nil))
            if symlink {
                let link = root.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
                XCTAssertTrue(archive.writeSymlinkFile(atPath: link.path, withFileName: UUID().uuidString.lowercased() + ".voice.gguf", compressionLevel: 0, password: nil, aes: false))
            } else { XCTAssertTrue(archive.writeFile(atPath: input.path, withFileName: "manifest.json", withPassword: nil)) }
            XCTAssertTrue(archive.close())
            XCTAssertThrowsError(try store.importSharedVoice(realm: db, source: zip))
        }
        let id = try add(), output = try store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        var data = try Data(contentsOf: output.archive)
        func number(_ i: Int, _ width: Int) -> UInt64 { (0..<width).reduce(0) { $0 | UInt64(data[i+$1]) << (8*$1) } }
        let central = try XCTUnwrap((0..<data.count-46).first { number($0,4) == 0x02014b50 })
        let extra = central + 46 + Int(number(central+28,2))
        XCTAssertEqual(number(extra,2),1)
        for i in extra+4..<extra+12 { data[i] = 255 }
        let bad = root.appendingPathComponent("oversized.zip"); try data.write(to: bad)
        XCTAssertThrowsError(try store.importSharedVoice(realm: db, source: bad))
    }
    @MainActor func testCancelledExportDoesNotPublishOrLeaveShareDirectory() async throws {
        let id = try add(), configuration = db.configuration, store = store!
        let temp = FileManager.default.temporaryDirectory
        func shares() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: temp.path).filter { $0.hasPrefix("IrodoriVoiceShare-") }) }
        let before = try shares()
        let task = Task { try store.exportVoice(realm: Realm(configuration: configuration), voiceID: id, includeOriginal: false) }
        task.cancel()
        do { let output = try await task.value; try? FileManager.default.removeItem(at: output.directory); XCTFail("Cancelled export must not publish") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertEqual(try shares(), before)
    }
}

extension IrodoriVoiceAssetStoreTest {
    @MainActor func testExportAndDeletionRacePublishesCompleteSnapshotOrRejectsCleanly() async throws {
        let id = try add(), configuration = db.configuration, store = store!
        let expected = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)!.contentSHA256
        let exporting = Task.detached { try store.exportVoice(realm: Realm(configuration: configuration), voiceID: id, includeOriginal: false) }
        let deleting = Task.detached { try store.permanentlyDelete(realm: Realm(configuration: configuration), id: id) }
        let result = await exporting.result
        _ = await deleting.result
        db.refresh()
        try store.permanentlyDelete(realm: db, id: id) // retry is safe if the snapshot still held its lease.
        switch result {
        case .success(let snapshot):
            defer { try? FileManager.default.removeItem(at: snapshot.directory) }
            let extracted = root.appendingPathComponent("race-result")
            XCTAssertTrue(SSZipArchive.unzipFile(atPath: snapshot.archive.path, toDestination: extracted.path))
            XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(extracted.appendingPathComponent(id + ".voice.gguf"), maximum: IrodoriVoiceAssetStore.maximumVoiceBytes), expected)
        case .failure(let error): XCTAssertTrue(error is IrodoriAssetFailure)
        }
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testSharedNamesUseDisplayNameBoundBytesAndRetainUniqueUUID() {
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        for name in ["../声/名前\n秘密\u{202e}", String(repeating: "長い名前", count: 300), "😃", "", "A:B\\C", "e\u{301}"] {
            let file = IrodoriVoiceAssetStore.sharedArchiveFilename(displayName: name, voiceID: a)
            XCTAssertTrue(file.hasPrefix("IrodoriVoice-")); XCTAssertTrue(file.hasSuffix(a + ".novelspeaker-voice+zip"))
            XCTAssertLessThanOrEqual(file.utf8.count, "IrodoriVoice-".utf8.count + 80 + 1 + a.utf8.count + 1 + IrodoriVoiceAssetStore.archiveExtension.utf8.count)
            XCTAssertFalse(file.contains("/")); XCTAssertFalse(file.contains("\\")); XCTAssertFalse(file.contains("..")); XCTAssertFalse(file.contains("\n"))
            XCTAssertNotEqual(file, IrodoriVoiceAssetStore.sharedArchiveFilename(displayName: name, voiceID: b))
        }
    }
    func testProductIncomingImportRouteUsesManifestNotFilenameAndRejectsInvalidPayloads() throws {
        let id = try add()
        let output = try store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        let arbitraryName = root.appendingPathComponent("renamed unrelated.zip")
        try FileManager.default.copyItem(at: output.archive, to: arbitraryName)
        let target = try realm(); let destination = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("route-originals"))
        XCTAssertEqual(try NovelSpeakerUtility.ImportIrodoriVoiceArchive(url: arbitraryName, configuration: target.configuration, store: destination), id)
        let payload = root.appendingPathComponent("route-payload")
        XCTAssertTrue(SSZipArchive.unzipFile(atPath: output.archive.path, toDestination: payload.path))
        let manifestURL = payload.appendingPathComponent("manifest.json")
        let original = try Data(contentsOf: manifestURL)
        func repack(_ label: String) -> URL {
            let zip = root.appendingPathComponent(label + ".zip")
            XCTAssertTrue(SSZipArchive.createZipFile(atPath: zip.path, withContentsOfDirectory: payload.path))
            return zip
        }
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        manifest["format"] = "other-format/1"
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        XCTAssertThrowsError(try destination.importSharedVoice(realm: target, source: repack("unsupported")))
        try original.write(to: manifestURL)
        // Pre-marker archives remain supported, but still require the full content validation.
        manifest.removeValue(forKey: "format")
        try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
        let oldFormatID = try destination.importSharedVoice(realm: target, source: repack("old-format"))
        XCTAssertNotEqual(oldFormatID, id); XCTAssertEqual(target.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: oldFormatID)?.contentSHA256, target.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.contentSHA256)
        try original.write(to: manifestURL)
        try Data("damaged GGUF".utf8).write(to: payload.appendingPathComponent(id + ".voice.gguf"))
        XCTAssertThrowsError(try destination.importSharedVoice(realm: target, source: repack("bad-hash")))
        try FileManager.default.removeItem(at: payload.appendingPathComponent(id + ".voice.gguf"))
        XCTAssertThrowsError(try destination.importSharedVoice(realm: target, source: repack("missing-voice")))
        let invalid = root.appendingPathComponent("IrodoriVoice-fake.zip"); try Data("not zip".utf8).write(to: invalid)
        XCTAssertThrowsError(try destination.importSharedVoice(realm: target, source: invalid))
    }
    func testBoundedInflateRejectsForgedExpandedSizeAndCRC() throws {
        let id = try add(); let output = try store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        let original = try Data(contentsOf: output.archive)
        func n(_ d: Data, _ i: Int, _ c: Int) -> UInt64 { (0..<c).reduce(0) { $0 | UInt64(d[i+$1]) << (8*$1) } }
        let central = try XCTUnwrap((0..<original.count-46).first { n(original,$0,4) == 0x02014b50 })
        // Keep the ZIP syntactically valid and lie about a payload size inside ZIP64 extra fields.
        var small = original
        let name = Int(n(small,central+28,2)); let extraStart = central+46+name
        if n(small,central+24,4) == 0xffffffff {
            XCTAssertEqual(n(small,extraStart,2), 1)
            for index in 0..<8 { small[extraStart+4+index] = 0 }
        } else { for index in 0..<4 { small[central+24+index] = 0 } }
        let lie = root.appendingPathComponent("small-declared-size.zip"); try small.write(to: lie)
        XCTAssertThrowsError(try store.importSharedVoice(realm: db, source: lie))
        var crc = original; crc[central+16] ^= 1
        let corrupt = root.appendingPathComponent("bad-crc.zip"); try crc.write(to: corrupt)
        XCTAssertThrowsError(try store.importSharedVoice(realm: db, source: corrupt))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testBoundedInflatePreservesMultiBufferOriginalWAV() throws {
        let input = root.appendingPathComponent("large-synthetic-source.wav")
        let samples = (0..<144000).map { Float(sin(Double($0) * 0.173) * 0.1) }
        try IrodoriRuntime.referenceWav(samples, rate: 48000).write(to: input)
        let original = root.appendingPathComponent("large-source-package")
        _ = try IrodoriReferenceAudioStore.importAudio(source: input, destination: original)
        let voice = root.appendingPathComponent("large-source-voice.gguf"); try gguf(voice: true).write(to: voice)
        let id = try store.create(realm: db, displayName: "長い元音声", voice: voice, originalPackage: original)
        let shared = try store.exportVoice(realm: db, voiceID: id, includeOriginal: true)
        defer { try? FileManager.default.removeItem(at: shared.directory) }
        let target = try realm(); let restored = root.appendingPathComponent("large-restored-originals")
        let destination = IrodoriVoiceAssetStore(originalsDirectory: restored)
        XCTAssertEqual(try NovelSpeakerUtility.ImportIrodoriVoiceArchive(url: shared.archive, configuration: target.configuration, store: destination), id)
        let materialized = root.appendingPathComponent("roundtrip.wav")
        _ = try IrodoriReferenceAudioStore.materialize(package: restored.appendingPathComponent(id), destination: materialized)
        XCTAssertGreaterThan(try Data(contentsOf: materialized).count, 65536)
        XCTAssertEqual(try IrodoriReferenceAudioStore.waveDuration(materialized), 3, accuracy: 0.001)
    }
}


extension IrodoriVoiceAssetStoreTest {
    func testExplicitSharedZIPReimportUsesNewIdentityAndOldCloudCannotReturn() throws {
        let voice = root.appendingPathComponent("voice.gguf"); try gguf(voice: true).write(to: voice)
        let wav = root.appendingPathComponent("source.wav"); try IrodoriRuntime.referenceWav([Float](repeating: 0.1, count: 2400), rate: 24000).write(to: wav)
        let package = root.appendingPathComponent("package"); _ = try IrodoriReferenceAudioStore.importAudio(source: wav, destination: package)
        let oldID = try store.create(realm: db, displayName: "Restorable fixture", voice: voice, originalPackage: package)
        let old = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: oldID)); let cloud = old.record
        let hash = old.contentSHA256, owned = try XCTUnwrap(old.voiceFile?.filePath)
        let shared = try store.exportVoice(realm: db, voiceID: oldID, includeOriginal: true); defer { try? FileManager.default.removeItem(at: shared.directory) }
        try store.permanentlyDelete(realm: db, id: oldID)
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: oldID)); XCTAssertFalse(FileManager.default.fileExists(atPath: owned.path)); XCTAssertFalse(store.hasOriginal(voiceID: oldID))
        let ledger = try Data(contentsOf: store.originalsDirectory.appendingPathExtension("identities.json"))
        XCTAssertFalse(String(decoding: ledger, as: UTF8.self).contains(oldID))
        let fresh = try store.importSharedVoice(realm: db, source: shared.archive)
        XCTAssertNotEqual(fresh, oldID); let restored = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fresh))
        XCTAssertEqual(restored.displayName, "Restorable fixture"); XCTAssertEqual(restored.contentSHA256, hash); XCTAssertTrue(store.hasOriginal(voiceID: fresh))
        try store.receiveCloudVoice(realm: db, record: cloud)
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: oldID)); XCTAssertNotNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fresh))
        XCTAssertTrue(try store.deletedVoiceIDs().contains(oldID)); XCTAssertFalse(try store.deletedVoiceIDs().contains(fresh))
        let restarted = IrodoriVoiceAssetStore(originalsDirectory: store.originalsDirectory)
        try restarted.receiveRemoteDeletion(realm: db, id: oldID); XCTAssertNotNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fresh))
        let repeatZIP = try restarted.exportVoice(realm: db, voiceID: fresh, includeOriginal: true); defer { try? FileManager.default.removeItem(at: repeatZIP.directory) }
        let another = try restarted.importSharedVoice(realm: db, source: repeatZIP.archive)
        XCTAssertNotEqual(another, fresh); XCTAssertNotNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: fresh))
        XCTAssertNotNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: another))
    }
}

#if targetEnvironment(simulator)
extension IrodoriVoiceAssetStoreTest {
    private func assertBackupColor(_ actual: UIColor?, _ expected: UIColor, file: StaticString = #filePath, line: UInt = #line) {
        guard let actual else { XCTFail("Missing color", file: file, line: line); return }
        func components(_ color: UIColor) -> [CGFloat] {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha); return [red, green, blue, alpha]
        }
        let a = components(actual), e = components(expected)
        for i in 0..<4 { XCTAssertEqual(a[i], e[i], accuracy: 0.00001, file: file, line: line) }
    }
    func testBackupCanonicalColorAndMenuKeysRestoreViaProductionV21() throws {
        _ = try backupFixture(original: false)
        let foreground = UIColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 0.8), background = UIColor(red: 0.7, green: 0.6, blue: 0.5, alpha: 0.9)
        let source = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: db))
        for flag in [false, true] {
            try db.write { source.foregroundColor = foreground; source.backgroundColor = background; source.isMenuItemIsAddNovelSpeakerItemsOnly = flag }
            let zip = try backupZip(full: false); defer { try? FileManager.default.removeItem(at: zip) }
            let (folder, data) = try unpack(zip); let misc = try XCTUnwrap(data["misc_settings"] as? [String: Any]); let colors = try XCTUnwrap(misc["readingDisplayColor"] as? [String: Any])
            XCTAssertNotNil(colors["foreground"]); XCTAssertNotNil(colors["background"]); XCTAssertNil(colors["foregroundColor"]); XCTAssertNotNil(misc["isMenuItemIsAddSpeechModSettingOnly"]); XCTAssertNil(misc["isMenuItemIsAddNovelSpeakerItemsOnly"])
            let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target); let state = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: target))
            try target.write { state.foregroundColor = .magenta; state.backgroundColor = .green; state.isMenuItemIsAddNovelSpeakerItemsOnly = !flag }
            XCTAssertTrue(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_1_0(toplevelDictionary: data as NSDictionary, progressUpdate: { _ in }, extractedDirectory: folder) })
            target.refresh(); assertBackupColor(state.foregroundColor, foreground); assertBackupColor(state.backgroundColor, background); XCTAssertEqual(state.isMenuItemIsAddNovelSpeakerItemsOnly, flag)
        }
    }
}
#endif

#if targetEnvironment(simulator)
extension IrodoriVoiceAssetStoreTest {
    func testBackupColorMenuAliasesPrecedenceAndInvalidValuesKeepCurrent() throws {
        let target = try fullRealm(); _ = try NovelSpeakerUtility.repairRequiredSettings(realm: target); let state = try XCTUnwrap(RealmGlobalState.GetInstanceWith(realm: target))
        let red: [String: Any] = ["red": 1.0, "green": 0.0, "blue": 0.0, "alpha": 0.75]
        let blue: [String: Any] = ["red": 0.0, "green": 0.0, "blue": 1.0, "alpha": 0.5]
        func apply(_ misc: [String: Any]) { withBackupRealm(target) { NovelSpeakerUtility.RestoreGlobalState_V_2_0_0(dic: misc as NSDictionary, progressUpdate: { _ in }) }; target.refresh() }
        for flag in [false, true] {
            try target.write { state.foregroundColor = .green; state.backgroundColor = .green; state.isMenuItemIsAddNovelSpeakerItemsOnly = !flag }
            apply(["readingDisplayColor": ["foregroundColor": red, "backgroundColor": blue], "isMenuItemIsAddNovelSpeakerItemsOnly": flag])
            assertBackupColor(state.foregroundColor, UIColor(red: 1, green: 0, blue: 0, alpha: 0.75)); assertBackupColor(state.backgroundColor, UIColor(red: 0, green: 0, blue: 1, alpha: 0.5)); XCTAssertEqual(state.isMenuItemIsAddNovelSpeakerItemsOnly, flag)
        }
        apply(["readingDisplayColor": ["foreground": blue, "foregroundColor": red, "background": red, "backgroundColor": blue], "isMenuItemIsAddSpeechModSettingOnly": false, "isMenuItemIsAddNovelSpeakerItemsOnly": true])
        assertBackupColor(state.foregroundColor, UIColor(red: 0, green: 0, blue: 1, alpha: 0.5)); assertBackupColor(state.backgroundColor, UIColor(red: 1, green: 0, blue: 0, alpha: 0.75)); XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        let invalid: [Any] = [NSNull(), "red", [], ["red": true, "green": 0, "blue": 0, "alpha": 1], ["red": 2.0, "green": 0, "blue": 0, "alpha": 1], ["red": Double.nan, "green": 0, "blue": 0, "alpha": 1], ["red": 1, "green": 0, "blue": 0]]
        for value in invalid {
            apply(["readingDisplayColor": ["foreground": value, "foregroundColor": red, "background": value, "backgroundColor": blue], "isMenuItemIsAddSpeechModSettingOnly": "true", "isMenuItemIsAddNovelSpeakerItemsOnly": true])
            assertBackupColor(state.foregroundColor, UIColor(red: 0, green: 0, blue: 1, alpha: 0.5)); assertBackupColor(state.backgroundColor, UIColor(red: 1, green: 0, blue: 0, alpha: 0.75)); XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        }
        for bad in [NSNull(), 2, 0.5, [true]] as [Any] { apply(["isMenuItemIsAddSpeechModSettingOnly": bad]); XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly) }
        apply([:]); XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        // Existing numeric 0/1 payloads remain readable.
        apply(["isMenuItemIsAddSpeechModSettingOnly": NSNumber(value: 1)]); XCTAssertTrue(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        apply(["isMenuItemIsAddSpeechModSettingOnly": NSNumber(value: 0)]); XCTAssertFalse(state.isMenuItemIsAddNovelSpeakerItemsOnly)
        let old: [String: Any] = ["data_version": "2.0.0", "misc_settings": ["readingDisplayColor": ["foreground": red, "background": blue], "isMenuItemIsAddSpeechModSettingOnly": true]]
        XCTAssertTrue(withBackupRealm(target) { NovelSpeakerUtility.ProcessNovelSpeakerBackupJSONData_V_2_0_0(toplevelDictionary: old as NSDictionary, progressUpdate: { _ in }, extractedDirectory: nil) })
        assertBackupColor(state.foregroundColor, UIColor(red: 1, green: 0, blue: 0, alpha: 0.75)); XCTAssertTrue(state.isMenuItemIsAddNovelSpeakerItemsOnly)
    }
}
#endif

extension IrodoriVoiceAssetStoreTest {
    func testBatch66VoicesRoundTripOriginalTermsAndExplicitReimport() throws {
        let started = Date()
        func residentBytes() -> UInt64 {
            var info = mach_task_basic_info(), count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
            return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
        }
        let memoryBefore = residentBytes()
        var ids: [String] = []
        for index in 0..<66 {
            let url = root.appendingPathComponent("megabyte-\(index).gguf")
            var data = gguf(voice: true, sample: UInt32(index))
            data.append(Data(repeating: 0, count: 1024 * 1024 - data.count))
            try data.write(to: url)
            let id = try store.create(realm: db, displayName: "Batch Voice \(index)", voice: url, generationRecipe: recipeFixture()); ids.append(id)
        }
        let infoDir = store.originalsDirectory.appendingPathExtension("sharing")
        try FileManager.default.createDirectory(at: infoDir, withIntermediateDirectories: true)
        let info: [String: Any] = ["format":"irodori-voice-share/1", "source":"synthetic-fixture", "usageTerms":"Keep this per-voice condition", "consent":"fixture only", "rightsStatus":"not-recorded"]
        try JSONSerialization.data(withJSONObject: info).write(to: infoDir.appendingPathComponent(ids[0] + ".json"))
        let wav = root.appendingPathComponent("private-original-name.wav")
        try IrodoriRuntime.referenceWav([Float](repeating:0.1,count:4800),rate:48000).write(to:wav)
        _ = try IrodoriReferenceAudioStore.importAudio(source:wav,destination:store.originalsDirectory.appendingPathComponent(ids[0]))
        var progress: [(Int,Int)] = []
        let lock = NSLock()
        let output = try store.exportVoices(realm: db, voiceIDs: ids, includeOriginals: true) { done,total in lock.lock();progress.append((done,total));lock.unlock() }
        defer { try? FileManager.default.removeItem(at: output.directory) }
        let target = try realm(), targetStore = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("batch-target-originals"))
        defer { for row in target.objects(RealmIrodoriVoiceAsset.self) { if let url=row.voiceFile?.filePath {creamFiles.append(url)} } }
        let imported = try targetStore.importSharedVoices(realm: target, source: output.archive)
        XCTAssertEqual(imported.count,66);XCTAssertEqual(Set(imported),Set(ids));XCTAssertEqual(target.objects(RealmIrodoriVoiceAsset.self).count,66)
        for id in imported { XCTAssertEqual(try recipe(target, id), recipeFixture()) }
        XCTAssertTrue(targetStore.hasOriginal(voiceID:ids[0]));XCTAssertFalse(targetStore.hasOriginal(voiceID:ids[1]))
        let summary=try targetStore.sharingSummary(ids[0]);XCTAssertEqual(summary.source,"synthetic-fixture");XCTAssertEqual(summary.terms,"Keep this per-voice condition")
        XCTAssertNil(try targetStore.sharingSummary(ids[1]).terms)
        let repeated=try targetStore.importSharedVoices(realm:target,source:output.archive)
        XCTAssertEqual(repeated.count,66);XCTAssertTrue(Set(repeated).isDisjoint(with:Set(ids)));XCTAssertEqual(target.objects(RealmIrodoriVoiceAsset.self).count,132)
        XCTAssertTrue(target.objects(RealmSpeakerSetting.self).isEmpty)
        XCTAssertEqual(progress.last?.0,progress.last?.1)
        let evidence:[String:Any] = ["voices":66,"importedAfterRepeat":132,"archiveBytes":try output.archive.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0,"elapsedSeconds":Date().timeIntervalSince(started),"fixture":"66 synthetic GGUF of 1 MiB each; one 0.1s original; no native model","streamBufferBytes":65536,"inputVoiceBytes":66*1024*1024,"residentBeforeBytes":memoryBefore,"residentAfterBytes":residentBytes()]
        let data=try JSONSerialization.data(withJSONObject:evidence,options:[.prettyPrinted,.sortedKeys]);let attachment=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");attachment.name="batch-66-proof";attachment.lifetime = .keepAlways;add(attachment)
        print("IRODORI_BATCH_66 "+String(decoding:data,as:UTF8.self))
    }
    func testBatchCorruptLateMemberMissingVoiceAndUnknownManifestPublishNothing() throws {
        var ids:[String]=[]
        for index in 0..<4 { ids.append(try add(UInt32(index))) }
        let output=try store.exportVoices(realm:db,voiceIDs:ids,includeOriginals:false);defer {try? FileManager.default.removeItem(at:output.directory)}
        let target=try realm(), targetStore=IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("invalid-target"))
        let payload=root.appendingPathComponent("repack");try FileManager.default.createDirectory(at:payload,withIntermediateDirectories:true)
        XCTAssertTrue(SSZipArchive.unzipFile(atPath:output.archive.path,toDestination:payload.path))
        let manifestURL=payload.appendingPathComponent("manifest.json"),original=try Data(contentsOf:manifestURL)
        func pack(_ label:String)throws->URL {let url=root.appendingPathComponent(label+".zip");XCTAssertTrue(SSZipArchive.createZipFile(atPath:url.path,withContentsOfDirectory:payload.path));return url}
        let last=payload.appendingPathComponent(ids.last!+".voice.gguf"), good=try Data(contentsOf:last)
        try Data("broken".utf8).write(to:last)
        XCTAssertThrowsError(try targetStore.importSharedVoices(realm:target,source:pack("corrupt")))
        XCTAssertTrue(target.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath:targetStore.originalsDirectory.appendingPathExtension("sharing").appendingPathComponent(ids[0]+".json").path))
        try FileManager.default.removeItem(at:last)
        XCTAssertThrowsError(try targetStore.importSharedVoices(realm:target,source:pack("missing")))
        try good.write(to:last)
        var json=try XCTUnwrap(JSONSerialization.jsonObject(with:original) as? [String:Any]);json["format"]="irodori-voice-bundle/99"
        try JSONSerialization.data(withJSONObject:json).write(to:manifestURL)
        XCTAssertThrowsError(try targetStore.importSharedVoices(realm:target,source:pack("unknown")))
        XCTAssertTrue(target.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    @MainActor func testBatchCancellationBeforePublishAndExportRejectsDuplicateOrTooManyIDs() async throws {
        let id=try add()
        XCTAssertThrowsError(try store.exportVoices(realm:db,voiceIDs:[id,id],includeOriginals:false))
        XCTAssertThrowsError(try store.exportVoices(realm:db,voiceIDs:Array(repeating:id,count:101),includeOriginals:false))
        let output=try store.exportVoices(realm:db,voiceIDs:[id],includeOriginals:false);defer {try? FileManager.default.removeItem(at:output.directory)}
        let configuration=try realm().configuration, targetStore=IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("cancelled-target"))
        let job=Task {try Task.checkCancellation();return try targetStore.importSharedVoices(realm:Realm(configuration:configuration),source:output.archive)}
        job.cancel()
        do {_=try await job.value;XCTFail("cancelled import must not publish")}catch {XCTAssertTrue(error is CancellationError)}
        XCTAssertTrue(try Realm(configuration:configuration).objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
}

extension IrodoriVoiceAssetStoreTest {
    @MainActor func testBatchCancellationAfterPreparationLeavesNoRowsOrShareFiles() async throws {
        var ids:[String]=[];for index in 0..<3 {ids.append(try add(UInt32(index)))}
        let config=db.configuration, store=store!,temp=FileManager.default.temporaryDirectory
        func shares()throws->Set<String> {Set(try FileManager.default.contentsOfDirectory(atPath:temp.path).filter {$0.hasPrefix("IrodoriVoiceShare-") || $0.hasPrefix("IrodoriVoiceImport-")})}
        let before=try shares()
        let export=Task {try store.exportVoices(realm:Realm(configuration:config),voiceIDs:ids,includeOriginals:false) {done,_ in if done==1 {withUnsafeCurrentTask {$0?.cancel()}}}}
        do {_=try await export.value;XCTFail("cancelled staged export must not publish")}catch {XCTAssertTrue(error is CancellationError)}
        XCTAssertEqual(try shares(),before)
        let good=try store.exportVoices(realm:db,voiceIDs:ids,includeOriginals:false);defer {try? FileManager.default.removeItem(at:good.directory)}
        let target=try realm(), targetConfig=target.configuration,targetStore=IrodoriVoiceAssetStore(originalsDirectory:root.appendingPathComponent("mid-cancel-target"))
        let importing=Task {try targetStore.importSharedVoices(realm:Realm(configuration:targetConfig),source:good.archive) {done,_ in if done==1 {withUnsafeCurrentTask {$0?.cancel()}}}}
        do {_=try await importing.value;XCTFail("cancelled staged import must not publish")}catch {XCTAssertTrue(error is CancellationError)}
        target.refresh();XCTAssertTrue(target.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        XCTAssertEqual(try shares(),before.union([good.directory.lastPathComponent]))
    }
    func testDuplicateScanUsesActualVoiceBytesAndPreservesDistinctMetadata() throws {
        let a = try add(), b = try add(), c = try add(1)
        try db.write { db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: a)!.displayName = "First"; db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: b)!.displayName = "Second" }
        let infoDir = store.originalsDirectory.appendingPathExtension("sharing")
        try FileManager.default.createDirectory(at: infoDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["format":"irodori-voice-share/1", "source":"different origin", "usageTerms":"keep this condition", "rightsStatus":"not-recorded"]).write(to: infoDir.appendingPathComponent(b + ".json"))
        let result = try store.scanDuplicates(realm: db)
        XCTAssertEqual(result.groups.count, 1); XCTAssertTrue(result.unavailable.isEmpty)
        XCTAssertEqual(Set(result.groups[0].members.map(\.id)), Set([a,b])); XCTAssertFalse(result.groups[0].members.contains { $0.id == c })
        XCTAssertEqual(result.groups[0].members.first { $0.id == b }?.sharing.terms, "keep this condition")
        XCTAssertNil(result.groups[0].members.first { $0.id == a }?.sharing.terms)
        XCTAssertEqual(db.objects(RealmIrodoriVoiceAsset.self).count, 3)
    }
    func testDuplicateScanRejectsChangedBytesEvenWithOriginalSizeAndDate() throws {
        let a = try add(), b = try add()
        let url = db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: b)!.voiceFile!.filePath
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        try gguf(voice:true, sample:7).write(to:url)
        try FileManager.default.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath:url.path)
        let result = try store.scanDuplicates(realm:db)
        XCTAssertTrue(result.groups.isEmpty); XCTAssertEqual(result.unavailable.count,1)
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:a))
    }
    func testDuplicateDeleteRevalidatesKeeperAndKeepsItsFilesAndConditions() throws {
        let a = try add(), b = try add()
        let group = try XCTUnwrap(store.scanDuplicates(realm:db).groups.first)
        try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group)
        XCTAssertNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b))
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:a))
        XCTAssertTrue(try store.scanDuplicates(realm:db).groups.isEmpty)
        XCTAssertThrowsError(try store.beginUse(b)); XCTAssertNotNil(try store.beginUse(a))
    }
    func testDuplicateDeleteRejectsUsedVoiceAndNativeLease() throws {
        let a = try add(), b = try add()
        let speaker = RealmSpeakerSetting(); speaker.name = UUID().uuidString; speaker.type = "IRODORI"; speaker.voiceIdentifier = b
        try db.write { db.add(speaker) }
        let group = try XCTUnwrap(store.scanDuplicates(realm:db).groups.first)
        XCTAssertEqual(group.members.first { $0.id == b }?.speakerCount,1)
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group))
        try db.write { db.delete(speaker) }
        var lease = try store.beginUse(b)
        XCTAssertTrue(try store.scanDuplicates(realm:db).groups.first!.members.first { $0.id == b }!.inUse)
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group))
        withExtendedLifetime(lease) {}; lease = nil
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b))
    }
    func testDuplicateDeleteRejectsStaleGroupMissingKeeperAndSelf() throws {
        let a = try add(), b = try add()
        let group = try XCTUnwrap(store.scanDuplicates(realm:db).groups.first)
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:a,keeping:a,expectedGroup:group))
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:.init(id:"old", bytes:group.bytes, hash:group.hash, members:group.members)))
        try store.permanentlyDelete(realm:db,id:a)
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group))
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b))
    }
    func testDuplicateScanVerifiesCompatibilityRatherThanOnlyHash() throws {
        let a = try add(), b = try add()
        try db.write { db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b)!.compatibilityJSON = "{}" }
        let result = try store.scanDuplicates(realm:db)
        XCTAssertTrue(result.groups.isEmpty); XCTAssertEqual(result.unavailable.count,1)
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:a))
    }
    @MainActor func testDuplicateScan66MembersAndExplicitCancellationNeverMutates() async throws {
        let configuration = db.configuration
        var bytes = gguf(voice:true); bytes.append(Data(repeating:0,count:1024*1024-bytes.count))
        let input = root.appendingPathComponent("duplicate-megabyte.gguf"); try bytes.write(to:input)
        for index in 0..<66 { try store.create(realm:db,displayName:"Duplicate \(index)",voice:input) }
        let started = Date()
        let scan = try store.scanDuplicates(realm:db)
        print("IRODORI_DUPLICATE_66 voices=66 bytesEach=1048576 scanSeconds=\(Date().timeIntervalSince(started))")
        XCTAssertEqual(scan.groups.first?.members.count,66)
        let localStore = store!
        let task = Task.detached {
            let realm = try Realm(configuration:configuration)
            return try withUnsafeCurrentTask { task in
                try localStore.scanDuplicates(realm:realm) { done,_ in if done == 1 { task?.cancel() } }
            }
        }
        do { _ = try await task.value; XCTFail("cancelled scan must not publish partial groups") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(db.objects(RealmIrodoriVoiceAsset.self).count,66)
    }

    func testDuplicateDeleteRejectsChangedConditionsAfterScan() throws {
        let a = try add(), b = try add()
        let group = try XCTUnwrap(store.scanDuplicates(realm:db).groups.first)
        let directory = store.originalsDirectory.appendingPathExtension("sharing")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try JSONSerialization.data(withJSONObject:["format":"irodori-voice-share/1","usageTerms":"New condition after confirmation","rightsStatus":"not-recorded"]).write(to:directory.appendingPathComponent(b + ".json"))
        XCTAssertThrowsError(try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group))
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b))
    }

    func testDuplicateScanDoesNotHoldLibraryLockAcrossProgressAndHashing() throws {
        let a = try add(), b = try add()
        let localStore = store!
        _ = try store.scanDuplicates(realm:db) { done,_ in
            guard done == 1 else { return }
            let completed = DispatchSemaphore(value:0)
            DispatchQueue.global().async {
                let lease = try? localStore.beginUse(a)
                withExtendedLifetime(lease) {}
                completed.signal()
            }
            XCTAssertEqual(completed.wait(timeout:.now()+1), .success, "A native-use request must not wait for a whole-library scan")
        }
        XCTAssertNotNil(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:b))
    }

    func testDuplicateOriginalMetadataDifferencesRemainVisibleAndKeeperOriginalSurvives() throws {
        let a = try add(), b = try add()
        for (id, value) in [(a,Float(0.1)),(b,Float(0.2))] {
            let wav = root.appendingPathComponent(UUID().uuidString+".wav")
            try IrodoriRuntime.referenceWav([Float](repeating:value,count:4800),rate:48000).write(to:wav)
            _ = try IrodoriReferenceAudioStore.importAudio(source:wav,destination:store.originalsDirectory.appendingPathComponent(id))
        }
        let group = try XCTUnwrap(store.scanDuplicates(realm:db).groups.first)
        XCTAssertTrue(group.members.allSatisfy { $0.sharing.hasOriginal })
        XCTAssertNotEqual(group.members[0].originalMetadataSHA256,group.members[1].originalMetadataSHA256)
        try store.deleteDuplicate(realm:db,id:b,keeping:a,expectedGroup:group)
        XCTAssertTrue(store.hasOriginal(voiceID:a)); XCTAssertFalse(store.hasOriginal(voiceID:b))
    }

}


extension IrodoriVoiceAssetStoreTest {
    private func recipeFixture() -> IrodoriVoiceGenerationRecipe {
        .init(version: 1, caption: "穏やかな声。", text: "窓のそばに本があります。", nativeTexts: ["窓のそばに本があります。"], seed: 42, steps: 8,
              effectiveFloatOptions: ["speed": 1, "guidanceInstructions": 2], modelSHA256: String(repeating: "b", count: 64), modelBytes: 1234,
              runtimeVersion: "0.11.0", speechCommit: IrodoriModelCatalog.speechCommit, chunkPolicy: IrodoriTextChunker.policyVersion)
    }
    private func recipe(_ realm: Realm, _ id: String) throws -> IrodoriVoiceGenerationRecipe? {
        try IrodoriVoiceAssetStore.record(XCTUnwrap(realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))).compatibility.generationRecipe
    }
    func testGenerationRecipeSurvivesSingleBatchArchiveAndSyncCopyWithoutChangingIdentity() throws {
        let value = recipeFixture(); XCTAssertTrue(value.isValid)
        let voice = root.appendingPathComponent("recipe.voice.gguf"); try gguf(voice: true).write(to: voice)
        let id = try store.create(realm: db, displayName: "Generated fixture", voice: voice, generationRecipe: value)
        XCTAssertEqual(try recipe(db, id), value)
        store.refresh(realm: db)
        let signature = try store.resolve(voiceIdentifier: id, configuration: configuration).signature
        let without = try store.create(realm: db, displayName: "Imported fixture", voice: voice)
        store.refresh(realm: db)
        XCTAssertNil(try recipe(db, without))
        XCTAssertEqual(try store.resolve(voiceIdentifier: without, configuration: configuration).signature, signature)
        for batch in [false, true] {
            let output = try batch ? store.exportVoices(realm: db, voiceIDs: [id, without], includeOriginals: false) : store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
            defer { try? FileManager.default.removeItem(at: output.directory) }
            let target = try realm(), destination = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent(UUID().uuidString))
            let imported = try destination.importSharedVoices(realm: target, source: output.archive)
            XCTAssertTrue(imported.contains(id)); XCTAssertEqual(try recipe(target, id), value)
            if batch { XCTAssertNil(try recipe(target, without)) }
            for row in target.objects(RealmIrodoriVoiceAsset.self) { if let file = row.voiceFile?.filePath { creamFiles.append(file) } }
        }
        let archive = root.appendingPathComponent("recipe-backup")
        try store.exportArchive(realm: db, destination: archive)
        let target = try realm(), destination = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("recipe-restored"))
        try destination.restoreArchive(realm: target, source: archive)
        XCTAssertEqual(try recipe(target, id), value)
        let copied = try realm(); try destination.copy(realm: target, to: copied)
        XCTAssertEqual(try recipe(copied, id), value)
        for row in target.objects(RealmIrodoriVoiceAsset.self) { if let file = row.voiceFile?.filePath { creamFiles.append(file) } }
    }
    func testUnknownMalformedAndMissingRecipeDoNotDisableCompatibleVoice() throws {
        let id = try add(), row = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        let original = row.compatibilityJSON
        let compatibility = try IrodoriVoiceAssetStore.record(row).compatibility
        var dictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        for bad: Any in [["version": 99], "broken", ["version": 1, "caption": "incomplete"]] {
            dictionary["generationRecipe"] = bad
            let json = String(decoding: try JSONSerialization.data(withJSONObject: dictionary), as: UTF8.self)
            try db.write { row.compatibilityJSON = json }
            let decoded = try IrodoriVoiceAssetStore.record(row).compatibility
            XCTAssertEqual(decoded, compatibility); XCTAssertNil(decoded.generationRecipe)
            store.refresh(realm: db)
            XCTAssertNoThrow(try store.resolve(voiceIdentifier: id, configuration: configuration))
        }
    }
    func testInvalidOrOversizedRecipeIsRejectedAtNewRegistration() throws {
        let valid = recipeFixture()
        let bad = IrodoriVoiceGenerationRecipe(version: 1, caption: String(repeating: "a", count: 501), text: valid.text, nativeTexts: valid.nativeTexts,
            seed: valid.seed, steps: valid.steps, effectiveFloatOptions: valid.effectiveFloatOptions, modelSHA256: valid.modelSHA256, modelBytes: valid.modelBytes,
            runtimeVersion: valid.runtimeVersion, speechCommit: valid.speechCommit, chunkPolicy: valid.chunkPolicy)
        XCTAssertFalse(bad.isValid)
        let voice = root.appendingPathComponent("bad-recipe.gguf"); try gguf(voice: true).write(to: voice)
        XCTAssertThrowsError(try store.create(realm: db, displayName: "bad", voice: voice, generationRecipe: bad))
        XCTAssertTrue(db.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
}


extension IrodoriVoiceAssetStoreTest {
    func testDedicatedArchiveDocumentContractPreservesBackupAndRejectsOrdinaryZIPRouting() throws {
        XCTAssertEqual(IrodoriVoiceAssetStore.archiveExtension, "novelspeaker-voice+zip")
        let type = IrodoriVoiceAssetStore.archiveContentType
        XCTAssertEqual(type.identifier, IrodoriVoiceAssetStore.archiveTypeIdentifier)
        XCTAssertTrue(type.conforms(to: .zip))
        XCTAssertEqual(type.preferredFilenameExtension, "novelspeaker-voice+zip")
        XCTAssertEqual(IrodoriVoiceAssetStore.voiceFileContentType.preferredFilenameExtension, "gguf")
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let documents = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String:Any]])
        let types = documents.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        XCTAssertTrue(types.contains(IrodoriVoiceAssetStore.archiveTypeIdentifier))
        XCTAssertTrue(types.contains("com.limuraproducts.novelspeaker.backupdataziputi"))
        XCTAssertFalse(types.contains("public.zip-archive"))
        let exports = try XCTUnwrap(info["UTExportedTypeDeclarations"] as? [[String:Any]])
        let voice = try XCTUnwrap(exports.first { $0["UTTypeIdentifier"] as? String == IrodoriVoiceAssetStore.archiveTypeIdentifier })
        XCTAssertEqual((voice["UTTypeTagSpecification"] as? [String:Any])?["public.filename-extension"] as? String, "novelspeaker-voice+zip")
        let backup = try XCTUnwrap(exports.first { $0["UTTypeIdentifier"] as? String == "com.limuraproducts.novelspeaker.backupdataziputi" })
        XCTAssertEqual((backup["UTTypeTagSpecification"] as? [String:Any])?["public.filename-extension"] as? String, "novelspeaker-backup+zip")
        let newType=NovelSpeakerUtility.backupArchiveContentType
        XCTAssertTrue(types.contains(newType.identifier))
        XCTAssertEqual(newType.preferredFilenameExtension,"novelspeaker-backup-zip")
        XCTAssertTrue(newType.conforms(to:.data))
        XCTAssertTrue(newType.conforms(to:.content))
        XCTAssertFalse(newType.conforms(to:.zip),"Files must not unpack this document on tap")
        XCTAssertEqual(NovelSpeakerUtility.legacyBackupArchiveContentType.identifier,"com.limuraproducts.novelspeaker.backupdataziputi")
        // This historic declaration uses the PKWARE identifier rather than
        // the simulator SDK's UTType.zip identifier. Keep the exact old
        // declaration (also observed expanding in Files).
        XCTAssertEqual(backup["UTTypeConformsTo"] as? [String],["com.pkware.zip-archive"])
        for ext in ["novelspeaker-backup-zip","novelspeaker-backup+zip","NOVELSPEAKER-BACKUP-ZIP"] {
            XCTAssertEqual(NovelSpeakerUtility.BackupFileKind(url:root.appendingPathComponent("test."+ext)),.archive)
        }
        for ext in ["novelspeaker-backup-json","novelspeaker-backup+json"] {
            XCTAssertEqual(NovelSpeakerUtility.BackupFileKind(url:root.appendingPathComponent("test."+ext)),.json)
        }
        XCTAssertNil(NovelSpeakerUtility.BackupFileKind(url:root.appendingPathComponent("ordinary.zip")))
        XCTAssertNil(NovelSpeakerUtility.BackupFileKind(url:URL(string:"https://example.invalid/remote.novelspeaker-backup-zip")!))
        XCTAssertEqual(NovelSpeakerUtility.BackupFileKind(url:URL(string:"https://example.invalid/remote.novelspeaker-backup+json")!),.json)

        XCTAssertFalse(NovelSpeakerUtility.ProcessURL(url: root.appendingPathComponent("unrelated.zip")))
        XCTAssertFalse(IrodoriVoiceAssetStore.isVoiceArchive(root.appendingPathComponent("old.zip")))
        XCTAssertTrue(IrodoriVoiceAssetStore.isVoiceArchive(root.appendingPathComponent("old.NOVELSPEAKER-VOICE+ZIP")))
        XCTAssertFalse(IrodoriVoiceAssetStore.isVoiceArchive(URL(string:"https://example.invalid/a.novelspeaker-voice+zip")!))
    }
    func testValidNonVoiceZIPWithDedicatedExtensionIsRejectedWithoutRegistration() throws {
        let file = root.appendingPathComponent("not-a-voice." + IrodoriVoiceAssetStore.archiveExtension)
        let writer = SSZipArchive(path: file.path); XCTAssertTrue(writer.open())
        XCTAssertTrue(writer.write(Data("unrelated fixture".utf8), filename: "note.txt", withPassword: nil))
        XCTAssertTrue(writer.close())
        XCTAssertThrowsError(try store.importSharedVoices(realm: db, source: file))
        XCTAssertTrue(db.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    func testOldZIPContentAfterRenameImportsAndInvalidDedicatedArchivePublishesNothing() throws {
        let id = try add(), output = try store.exportVoice(realm: db, voiceID: id, includeOriginal: false)
        defer { try? FileManager.default.removeItem(at: output.directory) }
        XCTAssertEqual(output.archive.pathExtension, IrodoriVoiceAssetStore.archiveExtension)
        let old = root.appendingPathComponent("old.zip")
        try FileManager.default.copyItem(at: output.archive, to: old)
        let renamed = root.appendingPathComponent("renamed." + IrodoriVoiceAssetStore.archiveExtension)
        try FileManager.default.moveItem(at: old, to: renamed)
        let target = try realm(), destination = IrodoriVoiceAssetStore(originalsDirectory: root.appendingPathComponent("dedicated-target"))
        XCTAssertEqual(try destination.importSharedVoices(realm: target, source: renamed), [id])
        let invalid = root.appendingPathComponent("invalid." + IrodoriVoiceAssetStore.archiveExtension)
        try Data("not an archive".utf8).write(to: invalid)
        XCTAssertThrowsError(try destination.importSharedVoices(realm: target, source: invalid))
        XCTAssertEqual(target.objects(RealmIrodoriVoiceAsset.self).count, 1)
        for row in target.objects(RealmIrodoriVoiceAsset.self) { if let file = row.voiceFile?.filePath { creamFiles.append(file) } }
    }
    func testPeriodPaddingOnlyRecognizesTerminalJapanesePeriodAndWhitespace() {
        for text in ["文。","文。 \n\t　\r\n","文中。続き。"] {
            XCTAssertEqual(IrodoriSentencePause.frames(after:text,sampleRate:48000),48000)
        }
        for text in ["文、","文、\n　","普通の終わり","文。続き","", " \n　", "文。」", "sentence."] {
            XCTAssertEqual(IrodoriSentencePause.frames(after:text,sampleRate:48000),0)
        }
        XCTAssertEqual(IrodoriSentencePause.frames(after:"文。",sampleRate:.nan),0)
        XCTAssertEqual(IrodoriSentencePause.frames(after:"文。",sampleRate:0),0)
    }
    func testPeriodPaddingPreservesOriginalPCMAndAppliesOnceAtInternalAndDisplayEnds() throws {
        let a:[Float]=[0.25,-0.125,0,0.5],b:[Float]=[-0.5,0.125]
        var joined:[Float]=[]
        XCTAssertEqual(IrodoriSentencePause.append(a,text:"最初。\n　",sampleRate:48000,to:&joined),48000)
        XCTAssertEqual(IrodoriSentencePause.append(b,text:"次の文。",sampleRate:48000,to:&joined),48000)
        XCTAssertEqual(Array(joined.prefix(a.count)),a)
        XCTAssertTrue(joined[a.count..<a.count+48000].allSatisfy{$0==0})
        XCTAssertEqual(Array(joined[(a.count+48000)..<(a.count+48000+b.count)]),b)
        XCTAssertTrue(joined.suffix(48000).allSatisfy{$0==0})
        XCTAssertEqual(joined.count,a.count+b.count+96000)
        let alreadyQuiet:[Float]=[0.25]+[Float](repeating:0,count:9600)
        var additive:[Float]=[]
        XCTAssertEqual(IrodoriSentencePause.append(alreadyQuiet,text:"元から間がある。",sampleRate:48000,to:&additive),48000)
        XCTAssertEqual(Array(additive.prefix(alreadyQuiet.count)),alreadyQuiet)
        XCTAssertEqual(additive.count,alreadyQuiet.count+48000,"Add1000ms even when native PCM already has200ms quiet tail")
        var displayA:[Float]=[],displayB:[Float]=[]
        IrodoriSentencePause.append(a,text:"最初。",sampleRate:48000,to:&displayA)
        IrodoriSentencePause.append(b,text:"次の文、",sampleRate:48000,to:&displayB)
        XCTAssertEqual(displayA.count,a.count+48000);XCTAssertEqual(displayB,b)
        let paddingWav=try IrodoriRuntime.wav([Float](repeating:0,count:48000),rate:48000)
        XCTAssertEqual((paddingWav.count-44)/2,24000)
        XCTAssertEqual(Double(48000)/48000,1.0,accuracy:0.000001)
        XCTAssertEqual(Double(48000)/48000/2,0.5,accuracy:0.000001)
    }
    func testPaddingVersionKeepsOldCacheFilesButCannotReuseUnpaddedAudio() throws {
        let input=try store.resolve(configuration:configuration)
        let fields=[IrodoriVoiceAssetStore.runtimeVersion,input.modelSHA256,input.voiceSHA256,configuration.instructions,"steps=4","seed=1","wav24k16-v1",IrodoriTextChunker.policyVersion]
        let oldSignature=IrodoriVoiceAssetStore.digest(try JSONEncoder().encode(fields))
        let text="人工の試験文。"
        let oldKey=VoicevoxDiskCacheStore.key(text:text,preparedIrodoriSignature:oldSignature)
        let newKey=VoicevoxDiskCacheStore.key(text:text,preparedIrodoriSignature:input.signature)
        let hundredMsSignature=IrodoriVoiceAssetStore.digest(try JSONEncoder().encode(fields+["period-terminal-add100ms-v1"]))
        let hundredMsKey=VoicevoxDiskCacheStore.key(text:text,preparedIrodoriSignature:hundredMsSignature)
        XCTAssertNotEqual(oldKey,newKey);XCTAssertNotEqual(hundredMsKey,newKey)
        let cache=VoicevoxDiskCacheStore(rootDirectory:root.appendingPathComponent("padding-cache"))
        let oldAudio=Data([1,2,3]),newAudio=Data([4,5,6,7])
        try cache.store(novelID:"fixture",chapterNumber:1,key:oldKey,data:oldAudio,durationSeconds:1)
        try cache.store(novelID:"fixture",chapterNumber:1,key:hundredMsKey,data:oldAudio,durationSeconds:1.1)
        XCTAssertNil(cache.load(novelID:"fixture",chapterNumber:1,key:newKey))
        XCTAssertEqual(cache.load(novelID:"fixture",chapterNumber:1,key:oldKey),oldAudio)
        try cache.store(novelID:"fixture",chapterNumber:1,key:newKey,data:newAudio,durationSeconds:2.0)
        XCTAssertEqual(cache.load(novelID:"fixture",chapterNumber:1,key:newKey),newAudio)
        XCTAssertEqual(cache.load(novelID:"fixture",chapterNumber:1,key:newKey),newAudio,"Reading cached bytes must not append padding again")
        XCTAssertEqual(cache.load(novelID:"fixture",chapterNumber:1,key:oldKey),oldAudio,"No old file deletion")
        XCTAssertEqual(cache.load(novelID:"fixture",chapterNumber:1,key:hundredMsKey),oldAudio,"Old100ms trial remains stored but is not reused")
    }
    func testDescriptionCreationRemainsUnconditionedInsteadOfUsingBundledVoice() throws {
        let input = try store.resolve(configuration:configuration,includeBundledDefault:false)
        XCTAssertNil(input.voice);XCTAssertEqual(input.voiceSHA256,"none")
        XCTAssertNotEqual(input.signature,try store.resolve(configuration:configuration).signature)
        XCTAssertNotNil(try store.resolve(configuration:configuration).voice)
    }
    func testBundledVoiceVersionSurvivesSpeakerBackupRestoreWithoutRealmAsset() throws {
        db = try fullRealm()
        _ = try NovelSpeakerUtility.repairRequiredSettings(realm:db)
        let speaker = RealmSpeakerSetting(); speaker.name="builtin-fixture";speaker.type="IRODORI"
        speaker.voiceIdentifier=IrodoriVoiceAssetStore.defaultVoiceIdentifier
        try db.write {db.add(speaker)}
        let zip = try backupZip(full:false); defer {try? FileManager.default.removeItem(at:zip)}
        let (_, dictionary) = try unpack(zip)
        let data = try XCTUnwrap(dictionary["speaker_setting"] as? [[String:Any]])
        let row = try XCTUnwrap(data.first(where:{($0["name"] as? String)==speaker.name}))
        XCTAssertEqual(row["voiceIdentifier"] as? String,IrodoriVoiceAssetStore.defaultVoiceIdentifier)
        try db.write {db.delete(speaker)}
        withBackupRealm(db) { NovelSpeakerUtility.RestoreSpeakerSettings_V_2_0_0(speakerArray:[row] as NSArray,defaultSpeakerSettingID:"not-the-fixture",progressUpdate:{_ in}) }
        let restored = try XCTUnwrap(db.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"builtin-fixture"))
        XCTAssertEqual(restored.voiceIdentifier,IrodoriVoiceAssetStore.defaultVoiceIdentifier)
        XCTAssertEqual(try store.resolve(voiceIdentifier:restored.voiceIdentifier,configuration:configuration).voiceSHA256,"65e9ec91df313595f46f0d21b57906e4c7bb8499a26bfc47cad090939c3eba5b")
        XCTAssertTrue(db.objects(RealmIrodoriVoiceAsset.self).isEmpty)
    }
    func testIrodoriPCMConversionKeepsSilenceAndSentenceChunkBoundary() throws {
        let text=String(repeating:"あ",count:77)+"。"+String(repeating:"い",count:31)+"。"
        let chunks=IrodoriTextChunker.nativeInputs(text:text)
        XCTAssertEqual(chunks.map(\.text).joined(),text)
        XCTAssertEqual(chunks.map{$0.sourceUTF16Range.length},[78,32])
        let pcm=[Float](repeating:0,count:4800)+[Float](repeating:0.2,count:9600)+[Float](repeating:0,count:4800)
        let wav=try IrodoriRuntime.wav(pcm,rate:48000)
        let parsed=try XCTUnwrap(VoicevoxWavJoiner.parse(wav:wav))
        XCTAssertEqual(parsed.sampleRate,24000)
        let bytes=[UInt8](parsed.payload)
        let samples=stride(from:0,to:bytes.count,by:2).map{Int16(bitPattern:UInt16(bytes[$0]) | UInt16(bytes[$0+1])<<8)}
        let first=try XCTUnwrap(samples.firstIndex(where:{abs(Int($0))>64}))
        let last=try XCTUnwrap(samples.lastIndex(where:{abs(Int($0))>64}))
        XCTAssertEqual(Double(samples.count)/24000,0.4,accuracy:0.003)
        XCTAssertEqual(Double(first)/24000,0.1,accuracy:0.003)
        XCTAssertEqual(Double(samples.count-1-last)/24000,0.1,accuracy:0.003)
    }
    func testUnselectedReferenceUsesBundledDefaultButExplicitSelectionsKeepPriorityAndErrors() throws {
        XCTAssertTrue(db.objects(RealmIrodoriVoiceAsset.self).isEmpty)
        for id: String? in [nil, "", "irodori", IrodoriVoiceAssetStore.defaultVoiceIdentifier] {
            let input=try store.resolve(voiceIdentifier:id,configuration:configuration)
            XCTAssertEqual(input.voice?.lastPathComponent,"default.voice.gguf")
            XCTAssertEqual(input.voiceSHA256,"65e9ec91df313595f46f0d21b57906e4c7bb8499a26bfc47cad090939c3eba5b")
            XCTAssertEqual(input.signature,try store.resolve(voiceIdentifier:"irodori",configuration:configuration).signature)
        }
        let legacy=IrodoriConfiguration.directory.appendingPathComponent("legacy-ref-"+UUID().uuidString+".gguf")
        try gguf(voice:true).write(to:legacy);defer{try? FileManager.default.removeItem(at:legacy)}
        var legacyConfig=configuration!;legacyConfig.reference=legacy.lastPathComponent
        XCTAssertNotNil(try store.resolve(voiceIdentifier:"irodori",configuration:legacyConfig).voice)
        XCTAssertThrowsError(try store.resolve(voiceIdentifier:UUID().uuidString.lowercased(),configuration:configuration))
        let selected = try add()
        XCTAssertNotEqual(try store.resolve(voiceIdentifier:selected,configuration:configuration).voiceSHA256,try store.resolve(configuration:configuration).voiceSHA256)
        var changedModel = configuration!
        let incompatibleModel = IrodoriConfiguration.directory.appendingPathComponent("bad-codec-"+UUID().uuidString+".gguf")
        try gguf(voice:false,codec:String(repeating:"b",count:64)).write(to:incompatibleModel)
        defer {try? FileManager.default.removeItem(at:incompatibleModel)}
        changedModel.model = incompatibleModel.lastPathComponent
        XCTAssertThrowsError(try store.resolve(configuration:changedModel))
        let deleted=try add();try db.write{db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:deleted)!.isDeleted=true};store.refresh(realm:db)
        XCTAssertThrowsError(try store.resolve(voiceIdentifier:deleted,configuration:configuration))
        let corrupt=try add();let url=try XCTUnwrap(db.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:corrupt)?.voiceFile?.filePath)
        try Data([0]).write(to:url)
        XCTAssertThrowsError(try store.resolve(voiceIdentifier:corrupt,configuration:configuration))
        let incompatible=try add(codec:String(repeating:"b",count:64))
        XCTAssertThrowsError(try store.resolve(voiceIdentifier:incompatible,configuration:configuration))
    }

}

extension IrodoriVoiceAssetStoreTest {
    func testSpeakerAdapterDoesNotAcknowledgeMismatchedRecordIdentity() throws {
        let speaker = RealmSpeakerSetting()
        speaker.name = "ack-existing"
        speaker.displayName = "Keep"
        try db.write { db.add(speaker) }
        let wrong = speaker.record
        wrong["name"] = "different-key"
        let adapter = SpeakerDisplayNameSyncObject(configuration: db.configuration)
        XCTAssertThrowsError(try adapter.apply(record: wrong))
        db.refresh()
        XCTAssertEqual(speaker.displayName, "Keep")
        XCTAssertNil(db.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: "different-key"))

        let exact = speaker.record
        exact["displayName"] = "Confirmed"
        try adapter.apply(record: exact)
        db.refresh()
        XCTAssertEqual(speaker.displayName, "Confirmed")
    }

    func testCloudReceiveAcknowledgesOnlyVerifiedVoiceAndPreservesNewerMetadataOnRepair() throws {
        let id = try add()
        let original = try XCTUnwrap(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
        let originalURL = try XCTUnwrap(original.voiceFile?.filePath)
        let oldBytes = try Data(contentsOf: originalURL)
        let copiedURL = root.appendingPathComponent("staged-original.gguf")
        try oldBytes.write(to: copiedURL)
        let earlier = original.record
        earlier["voiceFile"] = CKAsset(fileURL: copiedURL)
        earlier["updatedDate"] = Date(timeIntervalSince1970: 1)
        let metadataOnly = original.record
        metadataOnly["voiceFile"] = nil
        metadataOnly["displayName"] = "Verified local bytes kept"
        let later = Date(timeIntervalSinceNow: 100)
        metadataOnly["updatedDate"] = later
        let sync = IrodoriVoiceSyncObject(configuration: db.configuration, store: store)
        try sync.apply(record: metadataOnly)
        db.refresh()
        XCTAssertEqual(original.displayName, "Verified local bytes kept")
        XCTAssertEqual(original.updatedDate, later)
        XCTAssertEqual(try Data(contentsOf: originalURL), oldBytes)

        let staleTombstone = original.record
        staleTombstone["isDeleted"] = true
        staleTombstone["updatedDate"] = Date(timeIntervalSince1970: 1)
        try sync.apply(record: staleTombstone)
        db.refresh()
        XCTAssertFalse(original.isDeleted)

        // Missing remote payload cannot be acknowledged when the old bytes are gone.
        try FileManager.default.removeItem(at: originalURL)
        XCTAssertThrowsError(try sync.apply(record: metadataOnly))
        db.refresh()
        XCTAssertEqual(original.displayName, "Verified local bytes kept")
        XCTAssertEqual(original.updatedDate, later)

        // Verified immutable content may repair the missing file; old metadata must not win.
        try sync.apply(record: earlier)
        db.refresh()
        XCTAssertEqual(original.displayName, "Verified local bytes kept")
        XCTAssertEqual(original.updatedDate, later)
        let repaired = try XCTUnwrap(original.voiceFile?.filePath)
        XCTAssertEqual(try Data(contentsOf: repaired), oldBytes)
        try sync.applyDeletion(recordID: earlier.recordID)
        try sync.apply(record: earlier)
        db.refresh()
        XCTAssertNil(db.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id))
    }
}

extension IrodoriVoiceAssetStoreTest {
    private func portraitFixture(transparent:Bool, detailed:Bool=false)throws->ManualDialogueUserImageStore.Finished {
        var seed:UInt32=56
        var pixels=[UInt8](repeating:0,count:512*512*4)
        for y in 0..<512 {
            for x in 0..<512 {
                let i=4*(y*512+x)
                seed=seed &* 1664525 &+ 1013904223
                let alpha = transparent && (x-256)*(x-256)+(y-256)*(y-256)>220*220 ? 0 : 255
                let grain=detailed ? Int((seed>>24)&0x3f) : 0
                pixels[i]=UInt8((x/3+y/7+grain)&255)
                pixels[i+1]=UInt8((y/3+x/9+grain*2)&255)
                pixels[i+2]=UInt8(((x+y)/4+grain*3)&255)
                pixels[i+3]=UInt8(alpha)
                if alpha==0 {pixels[i]=0;pixels[i+1]=0;pixels[i+2]=0}
            }
        }
        let provider=try XCTUnwrap(CGDataProvider(data:Data(pixels) as CFData))
        let image=try XCTUnwrap(CGImage(width:512,height:512,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:512*4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
        let source=UIImage(cgImage:image)
        return try ManualDialogueUserImageStore.finish(XCTUnwrap(ManualDialogueUserImageStore.crop(source,zoom:1,x:0,y:0)))
    }

    func testPortraitCropsCompleteOnlyAndPeopleMarkersBoth() throws {
        let fixture=try backupFixture(original:false)
        let source=ManualDialogueUserImageStore(directory:root.appendingPathComponent("synthetic-crops-source"))
        let targetCrops=ManualDialogueUserImageStore(directory:root.appendingPathComponent("synthetic-crops-restored"))
        let jpeg=try portraitFixture(transparent:false,detailed:true), png=try portraitFixture(transparent:true)
        let noisy=try portraitFixture(transparent:true,detailed:true)
        print("Synthetic normalized crop bytes: detailed JPEG \(jpeg.data.count), smooth transparent PNG \(png.data.count), textured transparent PNG \(noisy.data.count)")
        XCTAssertEqual(jpeg.ext,"jpg");XCTAssertEqual(png.ext,"png")
        let jpegID=UUID(),pngID=UUID()
        XCTAssertTrue(source.commit(jpeg,id:jpegID,savePerson:{true}))
        XCTAssertTrue(source.commit(png,id:pngID,savePerson:{true}))
        try source.bind(jpegID,account:"synthetic-old-account-do-not-export",digest:XCTUnwrap(source.localCrop(jpegID)).digest)
        let rule=DialogueDetectionRule.japanese.rawValue,hash=ManualDialogueDetector.hash(fixture.text)
        try db.write {
            for novel in fixture.novels {ManualDialoguePeopleCompletion.mark(db,novelID:novel,chapter:1,hash:hash,rule:rule)}
        }
        for full in [false,true] {
            let archive=try withBackupRealm(db){try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(withAllStoryContent:full,portraitStore:source,progress:nil))}
            let (folder,json)=try unpack(archive)
            let markers=try XCTUnwrap((json["manual_dialogue"] as? [String:Any])?["peopleCompletion"] as? [[String:Any]])
            XCTAssertEqual(markers.count,2)
            print("Synthetic completion marker JSON bytes (2 pages): \(try JSONSerialization.data(withJSONObject:markers).count)")
            let files=folder.appendingPathComponent(ManualDialoguePortraitBackup.key)
            XCTAssertEqual(FileManager.default.fileExists(atPath:files.path),full)
            if full {
                let rows=try XCTUnwrap(json[ManualDialoguePortraitBackup.key] as? [[String:Any]])
                XCTAssertEqual(Set(rows.compactMap{$0["id"] as? String}),[jpegID.uuidString,pngID.uuidString])
                let raw=String(decoding:try JSONSerialization.data(withJSONObject:rows),as:UTF8.self)
                XCTAssertFalse(raw.contains("synthetic-old-account"));XCTAssertFalse(raw.contains("ledger"))
            } else {XCTAssertNil(json[ManualDialoguePortraitBackup.key])}
            let peer=try fullRealm();try NovelSpeakerUtility.repairRequiredSettings(realm:peer)
            XCTAssertTrue(withBackupRealm(peer){NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url:archive,progressUpdate:{_ in},portraitStore:targetCrops)})
            for novel in fixture.novels {XCTAssertTrue(ManualDialoguePeopleCompletion.matches(peer,novelID:novel,chapter:1,hash:hash,rule:rule))}
            if full {
                let restored=try targetCrops.syncEntries()
                let restoredJPEG=try XCTUnwrap(restored.first{$0.value.backupSourceID==jpegID}?.key)
                let restoredPNG=try XCTUnwrap(restored.first{$0.value.backupSourceID==pngID}?.key)
                XCTAssertNotEqual(restoredJPEG,jpegID);XCTAssertNotEqual(restoredPNG,pngID)
                XCTAssertEqual(try targetCrops.localCrop(restoredJPEG)?.data,jpeg.data)
                XCTAssertEqual(try targetCrops.localCrop(restoredPNG)?.data,png.data)
                XCTAssertNil(restored[restoredJPEG]?.account)
                try targetCrops.prepareAccount("synthetic-other-account")
                XCTAssertEqual(try targetCrops.syncEntries()[restoredJPEG]?.account,"synthetic-other-account")
                XCTAssertThrowsError(try targetCrops.bind(restoredJPEG,account:"different-account",digest:XCTUnwrap(targetCrops.localCrop(restoredJPEG)).digest))
                let entries=try XCTUnwrap(json["manual_dialogue"] as? [String:Any])
                try peer.write {
                    let changed=NovelSpeaker.Story(url:"",subtitle:"",content:"違う本文。",novelID:fixture.novels[0],chapterNumber:1,downloadDate:Date())
                    try FixedChapterDialogueAssignments.saveLocallyEditedStory(peer,story:changed)
                    try ManualDialoguePeopleCompletion.restoreBackup(peer,raw:entries["peopleCompletion"])
                }
                XCTAssertFalse(ManualDialoguePeopleCompletion.matches(peer,novelID:fixture.novels[0],chapter:1,hash:hash,rule:rule))
            } else {XCTAssertTrue(targetCrops.ids().isEmpty)}
            try? FileManager.default.removeItem(at:archive)
        }
        let support=try withBackupRealm(db){try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(forNovelIDArray:fixture.novels,forStorySaveNovelIDArray:fixture.novels,portraitStore:source,progress:nil))}
        let (_, supportJSON)=try unpack(support)
        XCTAssertNil(supportJSON[ManualDialoguePortraitBackup.key])
        XCTAssertNil((supportJSON["manual_dialogue"] as? [String:Any])?["peopleCompletion"])
        try? FileManager.default.removeItem(at:support)
    }

    func testPortraitCropArchiveRejectsOversizedMemberAndPreservesLocalTombstones() throws {
        let crop=try portraitFixture(transparent:false)
        let id=UUID(), target=ManualDialogueUserImageStore(directory:root.appendingPathComponent("synthetic-crops-tombstone"))
        XCTAssertTrue(target.commit(crop,id:id,savePerson:{true}))
        let exact=try XCTUnwrap(target.localCrop(id))
        try target.removeUnused(id,usage:{0},reserved:{false})
        XCTAssertNotEqual(try target.restoreBackupCrop(exact,id:id),id)
        XCTAssertNil(try target.localCrop(id))
        XCTAssertTrue(try target.syncEntries()[id]?.deleted==true)
        let staging=root.appendingPathComponent("oversized-portrait")
        let folder=staging.appendingPathComponent(ManualDialoguePortraitBackup.key)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try Data(count:ManualDialogueUserImageStore.maximumTransferBytes+1).write(to:folder.appendingPathComponent(id.uuidString+".jpg"))
        let zip=root.appendingPathComponent("oversized.zip")
        XCTAssertTrue(SSZipArchive.createZipFile(atPath:zip.path,withContentsOfDirectory:staging.path))
        XCTAssertFalse(KotoCheckPortraitCropMembers(zip.path))
        XCTAssertFalse(NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url:zip,progressUpdate:{_ in},portraitStore:target))

        // A normal small ZIP becomes invalid if the advertised decoded size
        // is forged. Guard actual stream output, not only directory metadata.
        let honest=root.appendingPathComponent("honest.zip")
        try Data(repeating:0x41,count:2048).write(to:folder.appendingPathComponent(id.uuidString+".jpg"))
        XCTAssertTrue(SSZipArchive.createZipFile(atPath:honest.path,withContentsOfDirectory:staging.path))
        XCTAssertTrue(KotoCheckPortraitCropMembers(honest.path))
        var forged=try Data(contentsOf:honest)
        var edited=0
        for i in 0..<(forged.count-46) where forged[i]==0x50 && forged[i+1]==0x4b && forged[i+2]==0x01 && forged[i+3]==0x02 {
            let length=Int(forged[i+28])+Int(forged[i+29])*256
            if i+46+length<=forged.count,
               String(decoding:forged[(i+46)..<(i+46+length)],as:UTF8.self).hasSuffix(".jpg") {
                forged.replaceSubrange((i+24)..<(i+28),with:[1,0,0,0])
                edited+=1
            }
        }
        XCTAssertEqual(edited,1)
        let lying=root.appendingPathComponent("lying.zip")
        try forged.write(to:lying)
        XCTAssertFalse(KotoCheckPortraitCropMembers(lying.path))
    }
}

extension IrodoriVoiceAssetStoreTest {
    func testCompleteBackupRestoresDeletedInUsePortraitWithoutReusingCloudID() throws {
        let fixture=try backupFixture(original:false)
        let pictures=ManualDialogueUserImageStore(directory:root.appendingPathComponent("synthetic-crop-restore"))
        let icon=try portraitFixture(transparent:true)
        let old=UUID()
        XCTAssertTrue(pictures.commit(icon,id:old,savePerson:{true}))
        let bytes=try XCTUnwrap(pictures.localCrop(old))
        // Exercise the same lifecycle with an existing account-bound old ID.
        // No CloudKit/account is used; the ledger scope is synthetic.
        try pictures.bind(old,account:"fixture-account",digest:bytes.digest)
        let people=Array(db.objects(RealmManualDialoguePerson.self))
        XCTAssertEqual(people.count,2)
        func style(_ id:UUID?, border:Int?=nil)throws->String {
            var s=ManualDialogueAvatarStyle(artwork:0)
            s.userImageID=id;s.border=border
            return String(decoding:try JSONEncoder().encode(s),as:UTF8.self)
        }
        try db.write {
            for person in people {person.avatarStyleJSON=try style(old);person.updatedDate=Date(timeIntervalSince1970:1)}
        }
        let archive=try withBackupRealm(db){try XCTUnwrap(NovelSpeakerUtility.CreateBackupData(withAllStoryContent:true,portraitStore:pictures,progress:nil))}
        defer {try? FileManager.default.removeItem(at:archive)}
        let references=try XCTUnwrap(ManualDialogueUserImageStore.references(realm:db)[old])
        try pictures.removeConfirmed(old,confirmed:references,current:{ManualDialogueUserImageStore.references(realm:self.db)[old] ?? []},reserved:{false})
        XCTAssertNil(pictures.image(old))
        XCTAssertFalse(pictures.ids().contains(old))
        let other=UUID()
        XCTAssertTrue(pictures.commit(try portraitFixture(transparent:false),id:other,savePerson:{true}))
        try db.write {
            people[0].name="手動で改名";people[0].avatarStyleJSON=try style(old,border:0x001122)
            people[0].updatedDate=Date()
            people[1].avatarStyleJSON=try style(other);people[1].updatedDate=Date()
        }
        func restore()->Bool {withBackupRealm(db){NovelSpeakerUtility.ProcessNovelSpeakerBackupFile_ZIPType(url:archive,progressUpdate:{_ in},portraitStore:pictures)}}
        XCTAssertTrue(restore())
        let restoredStyle=try XCTUnwrap(ManualDialogueAvatarStyle.decode(people[0].avatarStyleJSON))
        let replacement=try XCTUnwrap(restoredStyle.userImageID)
        XCTAssertNotEqual(replacement,old)
        XCTAssertEqual(restoredStyle.border,0x001122);XCTAssertEqual(people[0].name,"手動で改名")
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(people[1].avatarStyleJSON)?.userImageID,other)
        XCTAssertTrue(pictures.ids().contains(replacement))
        XCTAssertNotNil(pictures.image(replacement))
        XCTAssertEqual(try pictures.localCrop(replacement)?.data,icon.data)
        XCTAssertNil(pictures.image(old))
        let ledger=try pictures.syncEntries()
        XCTAssertEqual(ledger[old]?.account,"fixture-account")
        XCTAssertTrue(ledger[old]?.deleted==true)
        XCTAssertNil(ledger[replacement]?.account)
        XCTAssertNotEqual(ledger[replacement]?.restoredLocalOnly,true)
        try pictures.prepareAccount("fixture-account")
        try pictures.bind(replacement,account:"fixture-account",digest:bytes.digest)
        XCTAssertThrowsError(try pictures.bind(replacement,account:"different-account",digest:bytes.digest))
        XCTAssertTrue(restore())
        XCTAssertEqual(Set(pictures.ids()),Set([replacement,other]))
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(people[0].avatarStyleJSON)?.userImageID,replacement)
        XCTAssertEqual(ManualDialogueAvatarStyle.decode(people[1].avatarStyleJSON)?.userImageID,other)
        XCTAssertEqual(fixture.novels.count,2)
    }
}
