#if DEBUG && targetEnvironment(simulator) && !os(watchOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import class AVFAudio.AVSpeechSynthesisVoice
import Darwin
import WebKit
import RealmSwift
import SSZipArchive

/// Explicit, isolated UI launch fixture. It never loads native model weights.
private final class IrodoriPolicyModelProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var payloads: [String: Data] = [:]
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "models.test.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private var active: Bool { lock.lock(); defer { lock.unlock() }; return !stopped }
    override func startLoading() {
        guard let url = request.url, let data = Self.payloads[url.lastPathComponent] else { client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist)); return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [self] in
            guard active else { return }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(data.count)])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data.prefix(data.count / 2))
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { [self] in
                guard active else { return }
                client?.urlProtocol(self, didLoad: data.suffix(data.count - data.count / 2))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}

private final class IrodoriMissingCatalogProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var loads=0
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        let catalog=request.url?.lastPathComponent == "catalog.json"
        let payload:Data
        if catalog {
            Self.loads += 1
            let entry:[String:Any] = ["id":"missing-voice","name":"削除確認用","description":"人工試験の声","attributes":["voice_features":"人工試験"],"provenance":[:],"terms":["status":"pending","license":NSNull()],"image":NSNull(),"referenceWav":"voices/missing-voice/reference.wav","referenceAudio":["bytes":100,"sha256":String(repeating:"a",count:64)],"engines":["irodori-tts":["sha256":String(repeating:"b",count:64),"compatibility":"engines/irodori-tts/missing.compatibility.json","archive":["url":"engines/irodori-tts/missing.novelspeaker-voice+zip","bytes":100,"sha256":String(repeating:"c",count:64),"catalogID":"missing-voice","internalVoiceID":"11111111-1111-4111-8111-111111111111","rightsStatus":"pending"]]]]
            payload=try! JSONSerialization.data(withJSONObject:["schemaVersion":1,"voices":Self.loads == 1 ? [entry] : []])
        } else {payload=Data()}
        let response=HTTPURLResponse(url:request.url!,statusCode:catalog ? 200:404,httpVersion:"HTTP/1.1",headerFields:["Content-Length":String(payload.count)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:payload);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// In-memory accessibility fixtures: no request can reach a server or play audio.
private final class IrodoriCatalogAccessibilityProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        guard request.url?.lastPathComponent == "catalog.json" else{return} // Hold until explicit cancel.
        let names = ProcessInfo.processInfo.arguments.contains("-IrodoriCatalogBatch59Testing")
            ? (1...59).map { ("bulk-\($0)", "検証用の声 \($0)") }
            : [("ax-new","あ・未追加の声"),("ax-added","い・追加済みの声"),("ax-other","う・別の声")]
        let entries=names.map{id,name -> [String:Any] in
            ["id":id,"name":name,"description":"落ち着いた声・丁寧な話し方","attributes":[:],"provenance":[:],"terms":["status":"pending","license":NSNull()],"image":NSNull(),"referenceWav":"voices/\(id)/reference.wav","referenceAudio":["bytes":100,"sha256":String(repeating:"a",count:64)],"engines":["irodori-tts":["sha256":String(repeating:"b",count:64),"compatibility":"engines/irodori-tts/\(id).json","archive":["url":"engines/irodori-tts/\(id).novelspeaker-voice+zip","bytes":100,"sha256":String(repeating:"c",count:64),"catalogID":id,"internalVoiceID":"11111111-1111-4111-8111-111111111111","rightsStatus":"pending"]]]]
        }
        let data=try! JSONSerialization.data(withJSONObject:["schemaVersion":1,"voices":entries])
        let response=HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Length":String(data.count)])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed);client?.urlProtocol(self,didLoad:data);client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

enum IrodoriVoiceRegistrationUITestFixture {
    static var enabled: Bool { IrodoriConfiguration.isRegistrationUITesting }
    private static var retainedRealm: Realm?
    static let codec = String(repeating: "a", count: 64)
    static func gguf(voice: Bool, sample: UInt32 = 0, codec: String = codec, layout: UInt32 = 2) -> Data {
        var data = Data()
        func number(_ value: UInt64, _ width: Int) { for i in 0..<width { data.append(UInt8((value >> (i * 8)) & 255)) } }
        func string(_ value: String) { number(UInt64(value.utf8.count), 8); data.append(contentsOf: value.utf8) }
        var fields = [("general.architecture", voice ? "irodori-tts-voice" : "irodori-tts"), (voice ? "irodori-tts-voice.codec_sha256" : "irodori-tts.codec.sha256", codec)]
        if voice { fields += [("irodori-tts-voice.source", "references"), ("speech.requires", "0.0.0")] }
        data.append(contentsOf: "GGUF".utf8); number(3,4); number(1,8); number(UInt64(fields.count + 1),8)
        for (key, value) in fields { string(key); number(8,4); string(value) }
        string("speech.layout"); number(4,4); number(UInt64(layout),4)
        if voice {
            string("latent"); number(2,4); number(1,8); number(1,8); number(0,4); number(0,8)
            while data.count % 32 != 0 { data.append(0) }; number(UInt64(sample),4)
        }
        return data
    }
    final class Backend: IrodoriVoicePreparing, @unchecked Sendable {
        let delay: UInt64
        init(delay: UInt64 = 0) { self.delay = delay }
        func capabilities() async throws -> IrodoriVoiceCapabilities {
            if ProcessInfo.processInfo.arguments.contains("-IrodoriMissingModelTesting"), IrodoriConfiguration.current.model.isEmpty { throw IrodoriAssetFailure(code: "model") }
            return .init(caption: true, seed: true, steps: true, withoutReference: true)
        }
        func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice {
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let voice = directory.appendingPathComponent("voice.gguf"); try gguf(voice: true, sample: 1).write(to: voice)
            let wav = directory.appendingPathComponent("original.wav")
            try IrodoriRuntime.referenceWav((0..<4800).map { Float(Darwin.sin(Double($0) * 440.0 * 2.0 * Double.pi / 48000.0) * 0.1) }, rate: 48000).write(to: wav)
            let package = directory.appendingPathComponent("original")
            _ = try IrodoriReferenceAudioStore.importAudio(source: wav, destination: package)
            return .init(directory: directory, voice: voice, originalPackage: package, audition: wav)
        }
        func audition(voice: URL?, identifier: String?, text: String) async throws -> Data {
            if ProcessInfo.processInfo.arguments.contains("-IrodoriLibraryPreviewFailureTesting") {
                throw IrodoriAssetFailure(code: "format")
            }
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            try Task.checkCancellation()
            return try IrodoriRuntime.wav((0..<9600).map { Float(Darwin.sin(Double($0) * 440.0 * 2.0 * Double.pi / 48000.0) * 0.1) }, rate: 48000)
        }
        func cancel() {}
    }
    @MainActor static func auditionOperation(complete: @escaping () -> Void) -> SpeakerAuditionOperating? {
        guard ProcessInfo.processInfo.arguments.contains("-SpeakerAuditionDelayedTesting") else { return nil }
        return DelayedAuditionOperation(complete: complete)
    }
    @MainActor private final class DelayedAuditionOperation: SpeakerAuditionOperating {
        let complete: () -> Void
        var task: Task<Void, Never>?
        var stopped = false
        init(complete: @escaping () -> Void) { self.complete = complete }
        func start() { task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !self.stopped, !Task.isCancelled else { return }; self.complete()
        } }
        func stop() { stopped = true; task?.cancel() }
    }
    @available(iOS 16, *)
    @MainActor static func makeModel(speakerID: String?) -> IrodoriVoiceRegistrationModel {
        let backend = Backend(delay: ProcessInfo.processInfo.arguments.contains("-IrodoriVoiceRegistrationSlow") ? 30_000_000_000 : 0)
        let model = IrodoriVoiceRegistrationModel(speakerID: speakerID, backend: backend)
        if ProcessInfo.processInfo.arguments.contains("-IrodoriVoiceRegistrationMediaTesting") {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("UI範囲音声.wav")
            try? IrodoriRuntime.referenceWav((0..<480000).map { Float(Darwin.sin(Double($0) * 440.0 * 2.0 * Double.pi / 48000.0) * 0.1) }, rate:48000).write(to:file)
            model.inspectMedia(source:file)
        }
        return model
    }
    @available(iOS 16, *)
    @MainActor static func view(speakerID: String?, initialMode: IrodoriVoiceCreationMode? = nil, confirmationText: String? = nil) -> IrodoriVoiceRegistrationView {
        let model = makeModel(speakerID: speakerID)
        if let confirmationText { model.confirmationText = confirmationText }
        if ProcessInfo.processInfo.arguments.contains("-IrodoriVoiceRegistrationMediaTesting") {
            return IrodoriVoiceRegistrationView(model: model.newDraft(), importingModel: model, initialMode: initialMode)
        }
        return IrodoriVoiceRegistrationView(model: model, initialMode: initialMode)
    }
    @available(iOS 16, *)
    @MainActor static func missingCatalogModel(store:IrodoriVoiceAssetStore,realmProvider:@escaping ()throws->Realm)->IrodoriRemoteCatalogModel {
        let config=try! IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        return IrodoriRemoteCatalogModel(configuration:config,client:IrodoriCatalogClient(config,protocolClasses:[IrodoriMissingCatalogProtocol.self]),store:store,realmProvider:realmProvider)
    }
    @available(iOS 16, *)
    @MainActor static func accessibilityCatalogModel(store:IrodoriVoiceAssetStore,realmProvider:@escaping ()throws->Realm)->IrodoriRemoteCatalogModel {
        let config=try! IrodoriRemoteCatalogConfiguration(url:URL(string:"http://10.0.0.1/catalog.json")!,development:true)
        let model=IrodoriRemoteCatalogModel(configuration:config,client:IrodoriCatalogClient(config,protocolClasses:[IrodoriCatalogAccessibilityProtocol.self]),store:store,realmProvider:realmProvider)
        let realm = try! realmProvider()
        let voiceID = "11111111-1111-4111-8111-111111111111"
        let hash = String(repeating: "b", count: 64)
        let row = RealmIrodoriVoiceAsset()
        row.id = voiceID
        row.displayName = "い・追加済みの声"
        row.contentSHA256 = hash
        let compatibility: [String: Any] = [
            "source": "references", "codecSHA256": codec, "checkpoint": "", "layout": 2, "minimumRuntime": "0.0.0",
            "catalogInfo": ["version": 1, "catalogID": "ax-added", "catalogURL": config.url.absoluteString,
                            "internalVoiceID": voiceID, "voiceSHA256": hash, "entryJSON": "{}"],
        ]
        row.compatibilityJSON = String(decoding: try! JSONSerialization.data(withJSONObject: compatibility), as: UTF8.self)
        try! realm.write { realm.add(row, update: .modified) }
        Task { [weak model] in
            for _ in 0..<200 {
                guard let model else{return}
                if model.entries.count==3 {
                    model.completedImports.insert("ax-added");model.batchResults["ax-added"]="取得しました"
                    model.batchResults["ax-other"]="通信に失敗しました。再試行してください。";return
                }
                try? await Task.sleep(nanoseconds:20_000_000)
            }
        }
        return model
    }
    @available(iOS 16, *)
    @MainActor static func policyCatalogModel() -> IrodoriModelCatalogViewModel {
        var catalog = IrodoriModelCatalog.embedded
        var payloads: [String: Data] = [:]
        for index in catalog.models.indices {
            let data = gguf(voice: false, layout: UInt32(catalog.models[index].expectedLayout ?? 2)) + Data(repeating: UInt8(index + 1), count: 65536)
            catalog.models[index].bytes = UInt64(data.count)
            catalog.models[index].sha256 = IrodoriVoiceAssetStore.digest(data)
            catalog.models[index].url = "https://models.test.invalid/" + catalog.models[index].revision + "/" + catalog.models[index].filename
            payloads[catalog.models[index].filename] = data
        }
        IrodoriPolicyModelProtocol.payloads = payloads
        let root = IrodoriConfiguration.directory
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IrodoriPolicyModelProtocol.self]
        let installer = IrodoriModelInstaller(root: root, approved: catalog.models, configuration: config, fileValidator: { file in
            guard try IrodoriGGUF.read(file).strings["general.architecture"] == "irodori-tts" else { throw IrodoriModelCatalog.Failure.format }
        })
        let store = IrodoriModelCatalogStore(root: root.appendingPathComponent("PolicyCatalog"), embedded: catalog)
        return IrodoriModelCatalogViewModel(store: store, installer: installer, approved: catalog.models)
    }
    @available(iOS 16, *)
    @MainActor static func root() -> UIViewController {
        let args=ProcessInfo.processInfo.arguments
        var persistent:URL?
        if let index=args.firstIndex(of:"-SpeakerDisplayNamePersistence"),args.indices.contains(index+1),let token=UUID(uuidString:args[index+1]) {
            let folder=FileManager.default.temporaryDirectory.appendingPathComponent("SpeakerDisplayNamePersistence-"+token.uuidString)
            if args.contains("-SpeakerDisplayNamePersistenceCleanup") {try? FileManager.default.removeItem(at:folder)}
            else {try! FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true);persistent=folder.appendingPathComponent("fixture.realm")}
        }
        let reopening=persistent.map {FileManager.default.fileExists(atPath:$0.path)} ?? false
        let configuration = persistent.map {Realm.Configuration(fileURL:$0,schemaVersion:RealmUtil.currentSchemaVersion,migrationBlock:RealmUtil.MigrateFunc)} ?? Realm.Configuration(inMemoryIdentifier: "IrodoriRegistrationUI-" + UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion)
        RealmUtil.registrationUITestRealmConfiguration = configuration
        let realm = try! Realm(configuration: configuration); retainedRealm = realm
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriRegistrationUI-" + UUID().uuidString)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in ["ModelReceipts", "DownloadedModels", "ModelDownloads", "Catalog"] {
            try? FileManager.default.removeItem(at: IrodoriConfiguration.directory.appendingPathComponent(name))
        }
        try! FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
        let model = IrodoriConfiguration.directory.appendingPathComponent("registration-ui-fixture.gguf")
        try! gguf(voice: false).write(to: model)
        IrodoriConfiguration.registrationUITestConfiguration = .init(model: args.contains("-IrodoriMissingModelTesting") ? "" : model.lastPathComponent)
        if args.contains("-IrodoriModelManagementTesting") {
            let directory = IrodoriConfiguration.directory
            for entry in IrodoriModelCatalog.embedded.models.prefix(2) {
                let relative = "DownloadedModels/" + entry.sha256 + "-C0DEC0DE-0000-4000-8000-000000000001.gguf"
                let file = directory.appendingPathComponent(relative)
                try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: file.path, contents: Data())
                let handle = try! FileHandle(forWritingTo: file); try! handle.truncate(atOffset: entry.bytes); try! handle.close()
                let receipt = directory.appendingPathComponent("ModelReceipts/" + entry.sha256 + ".json")
                try! FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
                try! JSONEncoder().encode(["sha256": entry.sha256, "filename": relative]).write(to: receipt)
                if entry.id.hasSuffix("q4_k") { IrodoriConfiguration.registrationUITestConfiguration = .init(model: relative) }
            }
        }
        let store = IrodoriVoiceAssetStore.shared
        if reopening {
            store.refresh(realm:realm)
            let controller=SpeakerSettingsViewController()
            controller.navigationItem.leftBarButtonItem=UIBarButtonItem(title:"台詞割当（検証）",primaryAction:UIAction { [weak controller] _ in
                let screen=ManualDialogueViewController(style:.insetGrouped);screen.novelID="registration-manual-ui-fixture"
                controller?.navigationController?.pushViewController(screen,animated:true)
            })
            return UINavigationController(rootViewController:controller)
        }
        let speaker = RealmSpeakerSetting(); speaker.name = "UI検証話者"; speaker.type = "IRODORI"
        try! realm.write { realm.add(speaker) }
        let batchFixture = args.contains("-IrodoriBatch66Testing")
        var fixtureTitles = batchFixture ? (0..<66).map { String(format: "Batch Voice %02d", $0) } : ["登録済みの声A", "登録済みの声B", "未取得の声", "互換性のない声"]
        if !batchFixture, let index = args.firstIndex(of: "-IrodoriFixtureSecondVoiceName"), args.indices.contains(index + 1) {
            fixtureTitles[1] = args[index + 1]
        }
        for (index, title) in fixtureTitles.enumerated() {
            let voice = root.appendingPathComponent("\(index).gguf")
            try! gguf(voice: true, sample: args.contains("-IrodoriDuplicateTesting") && index == 1 ? 0 : UInt32(index), codec: !batchFixture && index == 3 ? String(repeating: "b", count: 64) : codec).write(to: voice)
            var originalPackage: URL?
            if index == 1, args.contains("-IrodoriVoiceExportTesting") {
                let wav = root.appendingPathComponent("private-fixture-original.wav")
                try! IrodoriRuntime.referenceWav([Float](repeating: 0.1, count: 4800), rate: 48000).write(to: wav)
                originalPackage = root.appendingPathComponent("export-original")
                _ = try! IrodoriReferenceAudioStore.importAudio(source: wav, destination: originalPackage!)
            }
            let id = try! store.create(realm: realm, displayName: title, voice: voice, originalPackage: originalPackage, assigningTo: index == 0 ? speaker.name : nil)
            if index == 1, args.contains("-IrodoriLegacyHiddenVoiceTesting") { try! store.setLibraryTrashed(realm: realm, id: id, trashed: true) }
            if !batchFixture, index == 2, let file = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.voiceFile?.filePath { try! FileManager.default.removeItem(at: file) }
        }
        _ = try! NovelSpeakerUtility.repairRequiredSettings(realm: realm)
        store.refresh(realm: realm)
        let novelID = "registration-manual-ui-fixture"
        try! realm.write {
            let novel = RealmNovel(); novel.dialogueDetectionRuleRaw = "japanese"; novel.novelID = novelID; novel.type = .UserCreated; novel.title = "架空の台詞検証"; novel.defaultSpeakerID = speaker.name
            novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1); realm.add(novel)
            RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "", content: "前。「参照音声の検証です。」後。", novelID: novelID, chapterNumber: 1, downloadDate: Date()))
            let person = RealmManualDialoguePerson(); person.novelID = novelID; person.name = "声登録の検証人物"; person.speakerID = speaker.name; realm.add(person)
        }
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of:"-SpeakerSettingsFixtureCount"),
           ProcessInfo.processInfo.arguments.indices.contains(index+1), let requested = Int(ProcessInfo.processInfo.arguments[index+1]) {
            let count = min(500,max(2,requested))
            let assetID = speaker.voiceIdentifier
            let additional = max(0, count - realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").count)
            try! realm.write {
                for index in 0..<additional {
                    let setting=RealmSpeakerSetting();setting.name=String(format:"性能検証話者%04d",index);setting.locale="ja-JP"
                    switch index % 3 {
                    case 0: setting.type="AVSpeechSynthesizer"
                    case 1: setting.type="VOICEVOX";setting.voiceIdentifier="99999999"
                    default: setting.type="IRODORI";setting.voiceIdentifier=assetID
                    }
                    realm.add(setting)
                }
            }
        }
        if args.contains("-SpeakerSettingsSummaryTesting") || args.contains("-SpeakerSettingsBulkEditTesting") {
            VoicevoxCore.cachedStyles=[VoicevoxStyle(name:"ノーマル",styleId:1234,speakerName:"検索用話者こはる",speakerUUID:"summary-fixture",vvmPath:"")]
            try! realm.write {
                for (index,name) in ["話者10","話者2","あおい","システム検索"].enumerated() {
                    let value=RealmSpeakerSetting();value.name=name;value.locale="ja-JP"
                    if index == 2 {value.type="VOICEVOX";value.voiceIdentifier="1234"}
                    else if index == 3 {value.type="AVSpeechSynthesizer"}
                    else {value.type="IRODORI";value.voiceIdentifier=speaker.voiceIdentifier}
                    realm.add(value)
                }
                let person=RealmManualDialoguePerson();person.novelID=novelID;person.name="検索用人物ひかり";person.speakerID="話者10";realm.add(person)
            }
        }
        if args.contains("-SpeakerDisplayNameSelectionTesting") {
            let first=try! RealmSpeakerSetting.create(realm:realm,displayName:"選択用話者2")
            _ = try! RealmSpeakerSetting.create(realm:realm,displayName:"選択用話者10")
            try! realm.write {
                realm.object(ofType:RealmNovel.self,forPrimaryKey:novelID)!.defaultSpeakerID=first.name
                let section=RealmSpeechSectionConfig();section.name="表示名の会話設定";section.speakerID=first.name
                section.targetNovelIDArray.append(novelID);realm.add(section)
            }
        }
        if args.contains("-SpeakerUnnamedStandardTesting") {
            try! realm.write {
                let unnamed = RealmSpeakerSetting()
                unnamed.name = "4E869F64-E381-4938-B305-61C5BF701E30"
                unnamed.type = "IRODORI"
                unnamed.locale = "ja-JP"
                unnamed.voiceIdentifier = speaker.voiceIdentifier
                realm.add(unnamed)
                RealmGlobalState.GetInstanceWith(realm: realm)!.defaultSpeakerID = unnamed.name
            }
        }
        var standardRenameOtherID:String?
        if args.contains("-SpeakerStandardRenameTesting") {
            try! realm.write {speaker.displayName="過去の標準名"}
            standardRenameOtherID=try! RealmSpeakerSetting.create(realm:realm,displayName:"標準").name
        }
        let controller = SpeakerSettingsViewController()
        if args.contains("-IrodoriConfirmationTextTesting") {
            controller.testText = "発話設定から受け取った確認文です。"
            controller.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "確認文（検証）", primaryAction: UIAction { [weak controller] _ in
                guard let controller else { return }
                let alert = UIAlertController(title: "発話設定の確認文", message: controller.testText, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default)); controller.present(alert, animated: false)
            })
        }
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "台詞割当（検証）", primaryAction: UIAction { [weak controller] _ in
            let screen = ManualDialogueViewController(style: .insetGrouped); screen.novelID = novelID
            controller?.navigationController?.pushViewController(screen, animated: true)
        })
        if args.contains("-AdditionalVoiceImprovementsTesting") {
            let system = RealmSpeakerSetting(); system.name = "fixture-system-speaker"; system.displayName = args.contains("-SpeakerPickerLongNamesTesting") ? "とても長い話者名の検証用システム音声・Long Speaker Name for Preview" : "検証用のシステム音声"; system.type = "AVSpeechSynthesizer"; system.locale = "ja-JP"
            system.voiceIdentifier = AVSpeechSynthesisVoice(language: "ja-JP")?.identifier ?? ""
            try! realm.write { realm.add(system) }
            controller.navigationItem.rightBarButtonItems = [
                UIBarButtonItem(title: "詳細検証", primaryAction: UIAction { [weak controller] _ in
                    let detail = NovelDetailViewController(); detail.novelID = novelID
                    controller?.navigationController?.pushViewController(detail, animated: true)
                }),
                UIBarButtonItem(title: "Ird設定", primaryAction: UIAction { [weak controller] _ in
                    controller?.navigationController?.pushViewController(UIHostingController(rootView: IrodoriSettingsView()), animated: true)
                }),
                UIBarButtonItem(title: "睡眠切替", primaryAction: UIAction { _ in
                    RealmUtil.RealmBlock { realm in guard let state = RealmGlobalState.GetInstanceWith(realm: realm) else { return }; RealmUtil.WriteWith(realm: realm) { _ in state.isNeedDisableIdleTimerWhenSpeechTime.toggle() } }
                })
            ]
        }
        if args.contains("-NovelSpeakerResumeRoutingTesting") {
            VoicevoxCacheLead.keepGeneratingBelowMinutes = 0
            VoicevoxCacheLimits.storesWhilePlaying = false
            let host = UIViewController()
            host.title = "同じ章の読み上げ検証"
            host.view.backgroundColor = .systemBackground
            let state = UILabel()
            state.accessibilityIdentifier = "ResumeEngineProbe"
            state.text = "idle"
            let stack = UIStackView(arrangedSubviews: [state])
            stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor, constant: 24),
                stack.leadingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
                stack.trailingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.trailingAnchor, constant: -20)
            ])
            let book = StorySpeaker.shared
            let storyID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
            let content = String(repeating: "これは切り替えを確認するための本文です。", count: 3)
            try! realm.write {
                RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "", content: content, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
            }
            let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID)!
            book.storyID = storyID
            book.ApplyStoryToSpeaker(story: story, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max, readLocation: 0)
            let block = book.speaker.speechBlockArray[0]
            let text = block.GenerateSpeechTextFrom(displayLocation: 0)
            let key = VoicevoxCore.cacheKey(text: text, styleId: IrodoriConfiguration.styleID, voiceIdentifier: block.voiceIdentifier)
            // Use a synthetic cached WAV so the fixture needs no native model weights.
            let data = try! IrodoriRuntime.wav([Float](repeating: 0, count: 48000 * 8), rate: 48000)
            try! VoicevoxDiskCacheStore.shared.store(novelID: novelID, chapterNumber: 1, key: key, data: data, durationSeconds: 8)
            book.speaker.speaker.speechDispatchObserverForTesting = { [weak state] requested, engine in
                let routed = (engine as? VoicevoxSpeaker)?.styleId == IrodoriConfiguration.styleID ? "IRODORI" : engine is Speaker ? "SYSTEM" : "OTHER"
                DispatchQueue.main.async { state?.text = "\(requested):\(routed)" }
            }
            func button(_ title: String, id: String, action: @escaping () -> Void) {
                let item = UIButton(type: .system)
                item.setTitle(title, for: .normal); item.accessibilityIdentifier = id
                item.addAction(UIAction { _ in action() }, for: .touchUpInside)
                stack.addArrangedSubview(item)
            }
            button("再生", id: "ResumeEnginePlay") {
                state.text = "starting"
                RealmUtil.RealmBlock { book.StartSpeech(realm: $0, withMaxSpeechTimeReset: true, callerInfo: nil, isNeedRepeatSpeech: false) }
            }
            button("停止", id: "ResumeEngineStop") {
                RealmUtil.RealmBlock { book.StopSpeech(realm: $0, stopAudioSession: false) }
                state.text = "stopped"
            }
            button("小説専用設定", id: "ResumeEngineDetails") { [weak host] in
                let detail = NovelDetailViewController()
                detail.novelID = novelID
                host?.navigationController?.pushViewController(detail, animated: true)
            }
            return UINavigationController(rootViewController: host)
        }
        if args.contains("-IrodoriVoiceURLTesting") || args.contains("-IrodoriBatchURLTesting") {
            let source = try! Realm(configuration: .init(inMemoryIdentifier: "VoiceURLSource-" + UUID().uuidString, schemaVersion: RealmUtil.currentSchemaVersion))
            let voice = root.appendingPathComponent("url-voice.gguf"); try! gguf(voice: true, sample: 77).write(to: voice)
            let id = try! store.create(realm: source, displayName: "OS取込用の声", voice: voice)
            let output: IrodoriVoiceAssetStore.SharedVoice
            if args.contains("-IrodoriBatchURLTesting") {
                var ids = [id]
                for index in 1...2 { ids.append(try! store.create(realm: source, displayName: "OS取込用の声" + String(index), voice: voice)) }
                output = try! store.exportVoices(realm: source, voiceIDs: ids, includeOriginals: false)
            } else { output = try! store.exportVoice(realm: source, voiceID: id, includeOriginal: false) }
            let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("VoiceImportFixture")
            try? FileManager.default.removeItem(at: folder)
            try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let zip = folder.appendingPathComponent(output.archive.lastPathComponent)
            try! FileManager.default.copyItem(at: output.archive, to: zip)
            try? FileManager.default.removeItem(at: output.directory)
            let bad = folder.appendingPathComponent("IrodoriVoice-invalid." + IrodoriVoiceAssetStore.archiveExtension)
            // A structurally valid ZIP with unrelated content must also show an import error.
            let unrelated = SSZipArchive(path: bad.path)
            precondition(unrelated.open())
            precondition(unrelated.write(Data("unrelated fixture".utf8), filename: "note.txt", withPassword: nil))
            precondition(unrelated.close())
            store.refresh(realm: realm)
            let pickerDelegate = SettingsViewController()
            func item(_ title: String, _ identifier: String, _ action: @escaping () -> Void) -> UIBarButtonItem {
                let button = UIBarButtonItem(title: title, primaryAction: UIAction { _ in action() }); button.accessibilityIdentifier = identifier; return button
            }
            func openThroughOS(_ url: URL) {
                // Real UIApplication -> LaunchServices -> SceneDelegate URL delivery.
                UIApplication.shared.open(URL(string: "novelspeaker://shareurl/" + url.absoluteString)!)
            }
            controller.navigationItem.rightBarButtonItems = [
                item("ZIPを開く", "OpenValidVoiceZIP", { openThroughOS(zip) }),
                item("不正ZIP", "OpenInvalidVoiceZIP", { openThroughOS(bad) }),
                item("書類選択", "ChooseVoiceZIP", { [weak controller] in
                    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [IrodoriVoiceAssetStore.archiveContentType], asCopy: false)
                    picker.directoryURL = folder; picker.delegate = pickerDelegate
                    controller?.present(picker, animated: true)
                })]
            if args.contains("-IrodoriBatchURLTesting") {
                controller.navigationItem.rightBarButtonItems?.append(item("取込件数", "BatchImportProbe", {
                    realm.refresh()
                    let count = realm.objects(RealmIrodoriVoiceAsset.self).filter("isDeleted = false AND displayName BEGINSWITH %@", "OS取込用の声").count
                    let current = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: speaker.voiceIdentifier)?.displayName ?? "missing"
                    let alert = UIAlertController(title: "BatchImportProbe", message: "voices=\(count) current=\(current)", preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "OK", style: .default)); controller.present(alert, animated: true)
                }))
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-IrodoriExternalSettingsTesting") {
            var stage = 0
            controller.navigationItem.rightBarButtonItem = UIBarButtonItem(title:"外部変更（検証）",primaryAction:UIAction { _ in
                realm.refresh()
                let current = realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:speaker.voiceIdentifier)
                try! realm.write {
                    switch stage {
                    case 0: current?.displayName = "外部で改名した声"; current?.updatedDate = Date(); speaker.displayName = "外部で改名した設定"
                    case 1: speaker.voiceIdentifier = realm.objects(RealmIrodoriVoiceAsset.self).first { $0.displayName == "登録済みの声B" }!.id
                    case 2: speaker.type = "AVSpeechSynthesizer"; speaker.locale = "ja-JP"
                    case 3: speaker.type = "IRODORI"
                    case 4: current?.isDeleted = true
                    default: current?.isDeleted = false
                    }
                }
                stage += 1
            })
        }
        if ProcessInfo.processInfo.arguments.contains("-SpeakerSettingsSummaryTesting") {
            var stage=0
            controller.navigationItem.rightBarButtonItem=UIBarButtonItem(title:"一覧更新（検証）",primaryAction:UIAction { _ in
                let value=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:"話者2")!
                try! realm.write {
                    switch stage {
                    case 0:
                        realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:speaker.voiceIdentifier)!.displayName="改名した登録声"
                    case 1: value.voiceIdentifier=realm.objects(RealmIrodoriVoiceAsset.self).first {$0.displayName == "登録済みの声B"}!.id
                    case 2: RealmGlobalState.GetInstanceWith(realm:realm)!.defaultSpeakerID="話者10"
                    case 3: realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:speaker.voiceIdentifier)!.isDeleted=true
                    default: realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:speaker.voiceIdentifier)!.isDeleted=false
                    }
                };stage += 1
            })
        }
        if args.contains("-SpeakerDisplayNameSelectionTesting") {
            controller.navigationItem.rightBarButtonItems=[
                UIBarButtonItem(title:"作品設定（検証）",primaryAction:UIAction { [weak controller] _ in
                    let screen=NovelDetailViewController();screen.novelID=novelID;controller?.navigationController?.pushViewController(screen,animated:true)
                }),
                UIBarButtonItem(title:"話者変更（検証）",primaryAction:UIAction { [weak controller] _ in
                    let screen=SpeechSectionConfigsViewController();screen.targetNovelID=novelID;controller?.navigationController?.pushViewController(screen,animated:true)
                })]
        }
        if let otherID=standardRenameOtherID {
            controller.navigationItem.rightBarButtonItem=UIBarButtonItem(title:"標準を変更（検証）",primaryAction:UIAction { _ in
                try! realm.write {RealmGlobalState.GetInstanceWith(realm:realm)!.defaultSpeakerID=otherID}
            })
        }
        if args.contains("-WebPageSearchTesting") {
            final class SearchReader: WebSpeechViewController {
                var overflowTop = false, overflowBottom = false, vertical = false
                var configured = false
                override func viewDidLoad() {
                    view.backgroundColor = .systemBackground
                    let web = CustomWKWebView(frame: .zero); textWebView = web
                    webSpeechTool.pageSearchDocumentWillChange = { [weak self] in self?.clearSearchView() }
                    view.addSubview(web); web.translatesAutoresizingMaskIntoConstraints = false
                    let chapter = UIButton(type: .system); chapter.setTitle("Fixture chapter", for: .normal)
                    chapter.accessibilityIdentifier = "PageSearchFixtureChapter"
                    chapter.addAction(UIAction { [weak self] _ in self?.loadFixture(changed: true) }, for: .touchUpInside)
                    view.addSubview(chapter); chapter.translatesAutoresizingMaskIntoConstraints = false
                    NSLayoutConstraint.activate([
                        web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), web.leadingAnchor.constraint(equalTo: view.leadingAnchor), web.trailingAnchor.constraint(equalTo: view.trailingAnchor), web.bottomAnchor.constraint(equalTo: chapter.topAnchor, constant: -55),
                        chapter.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor), chapter.centerXAnchor.constraint(equalTo: view.centerXAnchor), chapter.heightAnchor.constraint(equalToConstant: 44)
                    ])
                    let bar = SpeechViewBottomButtonBar(); view.addSubview(bar); bottomButtonBar = bar
                    let types: [SpeechViewButtonTypes] = overflowBottom ? [.searchByText] + Array(repeating: .detail, count: 12) + [.speechStop] : [.searchByText, .speechStop]
                    bar.setButtons(createSpeechViewButtonArray(novelID: "search-fixture", novelType: .UserCreated, aliveButtonSettings: types.map { SpeechViewButtonSetting(type: $0, isOn: true) }, buttonSize: 28, isForBottomBar: true))
                    NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: view.centerXAnchor), bar.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 8), bar.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8), bar.bottomAnchor.constraint(equalTo: chapter.topAnchor, constant: -4)])
                    loadFixture(changed: false)
                }
                func loadFixture(changed: Bool) {
                    clearSearchView(); title = "Loading fixture"
                    let text = changed ? "New chapter only." : "First needle. A |花婿(はなむこ) and 😀.\n" + String(repeating: "Filler text. ", count: 120) + "Second needle."
                    webSpeechTool.applyFromNovelSpeakerString(webView: textWebView!, content: text, foregroundColor: .label, backgroundColor: .systemBackground, font: .systemFont(ofSize: 20), viewType: vertical ? .webViewVertical : .webViewHorizontal, lineSpacingDisplayValue: 4, baseURL: nil) { [weak self] in self?.title = changed ? "New chapter ready" : "Search ready" }
                }
                override func viewWillAppear(_ animated: Bool) {}
                override func viewWillDisappear(_ animated: Bool) { clearSearchView() }
                override func viewDidDisappear(_ animated: Bool) { clearSearchView() }
                override func viewDidLayoutSubviews() {
                    if configured { forceUpdateUpperButtons() }
                }
                override func forceUpdateUpperButtons() {
                    let types: [SpeechViewButtonTypes] = overflowTop ? [.searchByText] + Array(repeating: .detail, count: 12) + [.speechStop] : [.searchByText, .speechStop]
                    assignUpperButtons(novelID: "search-fixture", novelType: .UserCreated, aliveButtonSettings: types.map { SpeechViewButtonSetting(type: $0, isOn: true) })
                }
                override func assignBottomButtons() {}
                override func viewDidAppear(_ animated: Bool) {
                    guard !configured else { return }; configured = true
                    let types: [SpeechViewButtonTypes] = overflowTop ? [.searchByText] + Array(repeating: .detail, count: 12) + [.speechStop] : [.searchByText, .speechStop]
                    assignUpperButtons(novelID: "search-fixture", novelType: .UserCreated, aliveButtonSettings: types.map { SpeechViewButtonSetting(type: $0, isOn: true) })
                }
            }
            let reader = SearchReader(); reader.overflowTop = args.contains("-WebSearchTopOverflow"); reader.overflowBottom = args.contains("-WebSearchBottomOverflow"); reader.vertical = args.contains("-WebSearchVertical")
            return UINavigationController(rootViewController: reader)
        }
        if args.contains("-ReaderAudioColorsTesting") {
            final class ColorReader: SpeechViewController {
                var cleanup: (() -> Void)?
                override func loadView() { view = UIView(); view.backgroundColor = .systemBackground }
                override func viewDidLoad() {}
                override func viewWillAppear(_ animated: Bool) {}
                override func viewDidAppear(_ animated: Bool) { forceUpdateUpperButtons(); assignBottomButtons() }
                override func viewDidLayoutSubviews() {}
                override func viewWillDisappear(_ animated: Bool) {}
                override func viewDidDisappear(_ animated: Bool) {}
                override func applyTheme() {}
                override func assignBottomButtons() {
                    guard ProcessInfo.processInfo.arguments.contains("-ReaderAudioColorsPlacementTesting") else { return }
                    let settings = RealmUtil.RealmBlock { RealmGlobalState.GetInstanceWith(realm: $0)?.GetSpeechViewBottomButtonSetting() ?? SpeechViewButtonSetting.bottomDefaultSetting }
                    bottomButtonBar?.removeFromSuperview(); bottomButtonBar = nil
                    let buttons = createSpeechViewButtonArray(novelID: "fixture-colors", novelType: .UserCreated, aliveButtonSettings: settings, buttonSize: 28, isForBottomBar: true)
                    guard !buttons.isEmpty else { return }
                    let bar = SpeechViewBottomButtonBar(); view.addSubview(bar); bar.setButtons(buttons); bottomButtonBar = bar
                    NSLayoutConstraint.activate([bar.centerXAnchor.constraint(equalTo: view.centerXAnchor), bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -2)])
                    syncAudioColorControls()
                }
                override func forceUpdateUpperButtons() {
                    if ProcessInfo.processInfo.arguments.contains("-ReaderAudioColorsPlacementTesting") {
                        let settings = RealmUtil.RealmBlock { RealmGlobalState.GetInstanceWith(realm: $0)?.GetSpeechViewButtonSetting() ?? SpeechViewButtonSetting.defaultSetting }
                        isUpperRightButtonsChanged = true; assignUpperButtons(novelID: "fixture-colors", novelType: .UserCreated, aliveButtonSettings: settings); return
                    }
                    guard let window = view.window else { return }
                    let args = ProcessInfo.processInfo.arguments
                    let forcedOverflow = args.contains("-ReaderAudioColorsOverflowTesting")
                    let crowded = forcedOverflow || args.contains("-ReaderAudioColorsCrowdedTesting")
                    // A 28pt button cannot fit more than window.width / 28 times,
                    // even at zero spacing. Exceed that upper bound in the fixture;
                    // the production width measurement and overflow selection still run.
                    let fillerCount = forcedOverflow ? max(8, Int(ceil(window.bounds.width / 28)) + 2) : 8
                    let settings: [SpeechViewButtonSetting] = crowded
                        ? [SpeechViewButtonSetting(type: .audioCacheColors, isOn: true), SpeechViewButtonSetting(type: .speechStop, isOn: true)] + Array(repeating: SpeechViewButtonSetting(type: .search, isOn: true), count: fillerCount)
                        : [SpeechViewButtonSetting(type: .audioCacheColors, isOn: true)]
                    isUpperRightButtonsChanged = true; assignUpperButtons(novelID: "fixture-colors", novelType: .UserCreated, aliveButtonSettings: settings)
                }
                deinit { cleanup?() }
            }
            let placement = args.contains("-ReaderAudioColorsPlacementTesting")
            if placement, let global = RealmGlobalState.GetInstanceWith(realm: realm) {
                let legacy = SpeechViewButtonSetting.defaultSetting.filter { $0.type != .audioCacheColors }.map { SpeechViewButtonSetting(type: $0.type, isOn: $0.type == .speechStop) }
                try! realm.write {
                    global.SetSpeechViewButtonSettingWith(realm: realm, newValue: legacy)
                    global.SetSpeechViewBottomButtonSettingWith(realm: realm, newValue: legacy.map { SpeechViewButtonSetting(type: $0.type, isOn: false) })
                }
            }
            let reader = ColorReader(); reader.loadViewIfNeeded()
            let textView = UITextView(); textView.font = .systemFont(ofSize: 22); textView.isEditable = false
            textView.backgroundColor = .systemBackground; textView.textColor = .label; textView.accessibilityIdentifier = "ReaderColorsText"
            let pieces = ["Narrator A: first generated passage. \u{1F600}\n", "Narrator B: ruby/reading passage.\n", "Narrator A: still ungenerated passage.\n", "System voice: always gray.\n", "Irodori fallback selected: still ungenerated.\n"]
            textView.text = pieces.joined()
            let stack = UIStackView(); stack.axis = .vertical; stack.spacing = 4; stack.translatesAutoresizingMaskIntoConstraints = false
            reader.view.addSubview(textView); reader.view.addSubview(stack); textView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([textView.topAnchor.constraint(equalTo: reader.view.safeAreaLayoutGuide.topAnchor), textView.leadingAnchor.constraint(equalTo: reader.view.leadingAnchor, constant: 12), textView.trailingAnchor.constraint(equalTo: reader.view.trailingAnchor, constant: -12), textView.bottomAnchor.constraint(equalTo: stack.topAnchor, constant: -4), stack.leadingAnchor.constraint(equalTo: reader.view.leadingAnchor, constant: 12), stack.trailingAnchor.constraint(equalTo: reader.view.trailingAnchor, constant: -12), stack.bottomAnchor.constraint(equalTo: reader.view.safeAreaLayoutGuide.bottomAnchor, constant: placement ? -50 : 0)])
            reader.textView = textView
            let memory = VoicevoxWavCache(entryCapacity: 1, totalByteLimit: 100)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("reader-colors-" + UUID().uuidString)
            let disk = VoicevoxDiskCacheStore(rootDirectory: root)
            reader.cleanup = { try? FileManager.default.removeItem(at: root) }
            let overlay = ReaderAudioColorOverlay(textView: textView, availability: { keys, novel, chapter in Set(keys.filter { memory.byteCount(key: $0) != nil || disk.contains(novelID: novel, chapterNumber: chapter, key: $0) }) })
            var offset = 0
            let segments = pieces.enumerated().map { index, text -> ReaderAudioColorSegment in
                defer { offset += text.utf16.count }
                return .init(range: NSRange(location: offset, length: text.utf16.count), speech: text, engine: index == 3 ? "AVSpeechSynthesizer" : "IRODORI", voice: index == 1 ? "B" : "A", speakerKey: index == 1 ? "B" : "A", key: index == 3 ? nil : ["A", "B", "C", "system", "F"][index])
            }
            overlay.configure(text: textView.text, novelID: "fixture-colors", chapter: 1, segments: segments)
            reader.audioColorOverlay = overlay
            let probe = UILabel(); probe.numberOfLines = 0; probe.font = .systemFont(ofSize: 12); probe.accessibilityIdentifier = "ReaderColorsProbe"; stack.addArrangedSubview(probe)
            func update() {
                let colored = segments.map { textView.textStorage.attribute(.backgroundColor, at: $0.range.location, effectiveRange: nil) != nil ? "1" : "0" }.joined()
                probe.text = "on=\(overlay.enabled),colors=\(colored),selection=\(textView.selectedRange.location):\(textView.selectedRange.length),snapshots=\(overlay.snapshotCount)"
            }
            let token = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: textView.textStorage, queue: .main) { _ in DispatchQueue.main.async { update() } }
            let oldCleanup = reader.cleanup; reader.cleanup = { NotificationCenter.default.removeObserver(token); oldCleanup?() }
            func control(_ id: String, _ action: @escaping () -> Void) {
                let button = UIButton(type: .system); button.setTitle(id, for: .normal); button.accessibilityIdentifier = id
                button.addAction(UIAction { _ in action(); update() }, for: .touchUpInside); stack.addArrangedSubview(button)
            }
            if placement {
                control("Fixture top placement") { reader.navigationController?.pushViewController(SpeechViewButtonSettingsViewController(), animated: true) }
                control("Fixture bottom placement") { reader.navigationController?.pushViewController(SpeechViewBottomButtonSettingsViewController(), animated: true) }
            }
            control("Fixture generate A") { memory.store(key: "A", data: Data([1])) }
            control("Fixture generate B") { try? disk.store(novelID: "fixture-colors", chapterNumber: 1, key: "B", data: Data([2]), durationSeconds: 1) }
            control("Fixture evict A") { memory.store(key: "other", data: Data([3])) }
            control("Fixture delete B") { disk.remove(novelID: "fixture-colors", chapterNumber: 1) }
            control("Fixture select") { textView.selectedRange = NSRange(location: 4, length: 5) }
            control("Fixture dark") { reader.overrideUserInterfaceStyle = reader.overrideUserInterfaceStyle == .dark ? .light : .dark }
            update()
            return UINavigationController(rootViewController: reader)
        }
        if args.contains("-IrodoriReaderStopTesting") {
            VoicevoxCacheLead.keepGeneratingBelowMinutes = 0
            VoicevoxCacheLimits.storesWhilePlaying = false
            let host = UIViewController(); host.view.backgroundColor = .systemBackground
            let stack = UIStackView(); stack.axis = .vertical; stack.spacing = 12; stack.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(stack)
            NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.leadingAnchor, constant: 20), stack.trailingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.trailingAnchor, constant: -20), stack.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor, constant: 12)])
            let book = StorySpeaker.shared, normal = SpeechViewController(), web = WebSpeechViewController()
            book.storyID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
            book.speaker.speechBlockArray = ["synthetic unread block", "next block"].map { CombinedSpeechBlock(block: SpeechBlockInfo(speechText: $0, displayText: $0, voiceIdentifier: "irodori", locale: "ja-JP", pitch: 1, rate: 1, volume: 0, delay: 0, isMod: false, type: "IRODORI")) }
            book.speaker.currentSpeakingLocation = 7
            final class ReaderObserver: NSObject, StorySpeakerDeletgate {
                let normal: SpeechViewController, web: WebSpeechViewController
                init(_ normal: SpeechViewController, _ web: WebSpeechViewController) { self.normal = normal; self.web = web }
                func storySpeakerStartSpeechEvent(storyID: String) { normal.storySpeakerStartSpeechEvent(storyID: storyID); web.storySpeakerStartSpeechEvent(storyID: storyID) }
                func storySpeakerStopSpeechEvent(storyID: String) { normal.storySpeakerStopSpeechEvent(storyID: storyID); web.storySpeakerStopSpeechEvent(storyID: storyID) }
                func storySpeakerUpdateReadingPoint(storyID: String, range: NSRange) {}
                func storySpeakerStoryChanged(story: Story) {}
            }
            let observer = ReaderObserver(normal, web)
            book.AddDelegate(delegate: observer)
            normal.registNotificationCenter(); web.registNotificationCenter()
            let probe = UILabel(); probe.numberOfLines = 0; probe.accessibilityIdentifier = "ReaderStopProbe"
            var count = 0, last = ""; var event = UUID()
            func update() { probe.text = "playing=\(book.isPlayng),position=\(book.speaker.currentLocation),announcements=\(count),pending=\(book.announceSpeaker.handler != nil)\n" + last }
            book.announceSpeaker.startForTesting = { text in count += 1; last = text; update() }
            let nativeTop = UIButton(type: .system), nativeBottom = UIButton(type: .system), webTop = UIButton(type: .system), webBottom = UIButton(type: .system)
            normal.startStopButton = nativeTop; normal.bottomStartStopButton = nativeBottom; web.startStopButton = webTop; web.bottomStartStopButton = webBottom
            for (id, button) in [("NativeReaderPlay", nativeTop), ("NativeReaderBottomPlay", nativeBottom), ("WebReaderPlay", webTop), ("WebReaderBottomPlay", webBottom)] {
                button.accessibilityIdentifier = id; button.heightAnchor.constraint(equalToConstant: 44).isActive = true; stack.addArrangedSubview(button)
                button.addAction(UIAction { _ in
                    book.prepareAnnouncementsForNewPlayback(); book.speaker.m_IsSpeaking = true; event = UUID()
                    observer.storySpeakerStartSpeechEvent(storyID: book.storyID); update()
                }, for: .touchUpInside)
            }
            func control(_ title: String, action: @escaping () -> Void) {
                let button = UIButton(type: .system); button.setTitle(title, for: .normal); button.addAction(UIAction { _ in action(); update() }, for: .touchUpInside); stack.addArrangedSubview(button)
            }
            control("Fixture exhaust") { book.speaker.interruptSpeakForIrodoriExhaustion(reason: "synthetic background exhaustion", eventID: event) }
            control("Fixture duplicate") { book.interruptSpeakForIrodoriExhaustion(reason: "duplicate", eventID: event) }
            control("Fixture foreground") { NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
            control("Fixture stop") { RealmUtil.RealmBlock { realm in book.StopSpeech(realm: realm, stopAudioSession: false) } }
            stack.addArrangedSubview(probe); book.speaker.m_IsSpeaking = true; normal.syncReaderPlaybackControls(); web.syncReaderPlaybackControls(); update()
            return host
        }
        if let token = PreGeneratedAudioPreferences.fixtureToken {
            let defaults = PreGeneratedAudioPreferences.defaults
            defaults.removePersistentDomain(forName: "PreGeneratedAudioUITest-" + token)
            VoicevoxCacheLead.keepGeneratingBelowMinutes = 30
            VoicevoxTemporaryAudio.keepBehindMinutes = 20
            VoicevoxCacheLimits.maximumTotalMegabytes = 4096
            VoicevoxCacheLimits.minimumFreeMegabytes = 1024
            VoicevoxCacheLimits.storesWhilePlaying = false
            var legacy = IrodoriConfiguration.current
            legacy.reference = "legacy-reference-fixture.wav"
            legacy.instructions = "legacy-instructions-fixture"
            IrodoriConfiguration.registrationUITestConfiguration = legacy
            let cache = VoicevoxDiskCacheStore.shared
            cache.removeAll() // Only the explicit token's artificial directory.
            if !args.contains("-PreGeneratedAudioTemporaryOnly") {
                try! cache.store(novelID: novelID, chapterNumber: 1, key: "fixture-voicevox", data: Data(repeating: 1, count: 1024), durationSeconds: 60)
            }
            try! cache.store(novelID: novelID, chapterNumber: 1, key: "fixture-irodori", data: Data(repeating: 2, count: 1024), durationSeconds: 60, area: .temporary)
            VoicevoxCacheGenerationState.shared.setEnabled(true, novelID: novelID)
            let sentinel = VoicevoxDiskCacheStore.defaultRootDirectory().deletingLastPathComponent().appendingPathComponent("voice.gguf")
            try! Data("fixture voice outside cache".utf8).write(to: sentinel)
            if args.contains("-PreGeneratedAudioDirectManageTesting") { return UINavigationController(rootViewController: VoicevoxCacheManageViewController()) }
            let screen = SettingsViewController()
            screen.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "検証状態", primaryAction: UIAction { _ in
                let intact = (try? Data(contentsOf: sentinel)) == Data("fixture voice outside cache".utf8)
                let config = IrodoriConfiguration.current
                let legacyIntact = config.reference == "legacy-reference-fixture.wav" && config.instructions == "legacy-instructions-fixture"
                let text = "legacy=\(legacyIntact),fallback=\(config.fallback),prepared=\(cache.totalSummary().entryCount),temporary=\(cache.temporaryTotalSummary().entryCount),enabled=\(VoicevoxCacheGenerationState.shared.isEnabled(novelID: novelID)),voice=\(intact),lead=\(VoicevoxCacheLead.keepGeneratingBelowMinutes),behind=\(VoicevoxTemporaryAudio.keepBehindMinutes),limit=\(VoicevoxCacheLimits.maximumTotalMegabytes),free=\(VoicevoxCacheLimits.minimumFreeMegabytes),stores=\(VoicevoxCacheLimits.storesWhilePlaying)"
                let alert = UIAlertController(title: "人工データの状態", message: text, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "閉じる", style: .cancel))
                screen.present(alert, animated: true)
            })
            return UINavigationController(rootViewController: screen)
        }
        if args.contains("-IrodoriFallbackTesting") {
            let primary = speaker.voiceIdentifier
            try! realm.write { speaker.irodoriFallbackVoiceIdentifier = "fixture-removed-system-voice"; speaker.volume = 0.05 }
            controller.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "代替の検証状態", primaryAction: UIAction { _ in
                let multi = MultiVoiceSpeaker()
                let a = multi.getSpeaker(voiceIdentifier: primary, locale: "ja-JP", type: "IRODORI", fallbackVoiceIdentifier: "A")
                let b = multi.getSpeaker(voiceIdentifier: primary, locale: "ja-JP", type: "IRODORI", fallbackVoiceIdentifier: "B")
                let again = multi.getSpeaker(voiceIdentifier: primary, locale: "ja-JP", type: "IRODORI", fallbackVoiceIdentifier: "B")
                let text = "primaryUnchanged=\(speaker.voiceIdentifier == primary),empty=\(speaker.irodoriFallbackVoiceIdentifier.isEmpty),instancesSeparated=\(a !== b),samePolicyReused=\(b === again)"
                let alert = UIAlertController(title: "人工設定の状態", message: text, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "閉じる", style: .cancel)); controller.present(alert, animated: true)
            })
        }
        if args.contains("-IrodoriPolicyTesting") {
            controller.navigationItem.leftBarButtonItem = nil
            let button = UIBarButtonItem(image: UIImage(systemName: "gearshape"), primaryAction: UIAction { [weak controller] _ in
                controller?.navigationController?.pushViewController(UIHostingController(rootView: IrodoriSettingsView()), animated: true)
            })
            button.accessibilityIdentifier = "IrodoriPolicySettings"
            controller.navigationItem.rightBarButtonItem?.image = UIImage(systemName: "checkmark.circle")
            controller.navigationItem.rightBarButtonItem?.title = nil
            controller.navigationItem.rightBarButtonItem?.accessibilityLabel = "代替の検証状態"
            controller.navigationItem.rightBarButtonItems = [button] + (controller.navigationItem.rightBarButtonItems ?? [])
        }
        if args.contains("-IrodoriModelManagementTesting") || args.contains("-IrodoriPolicyModelFlowTesting") {
            try! realm.write { RealmGlobalState.GetInstanceWith(realm: realm)?.IsNeedConfirmDeleteBook = false }
        }
        if args.contains("-IrodoriDirectSettingsTesting") { return UINavigationController(rootViewController: UIHostingController(rootView: IrodoriSettingsView())) }
        return UINavigationController(rootViewController: controller)
    }
}
#endif
