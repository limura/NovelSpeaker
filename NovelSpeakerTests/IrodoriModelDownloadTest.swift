import CryptoKit
import XCTest
import Foundation
import UIKit
@testable import NovelSpeaker

#if targetEnvironment(simulator)
final class IrodoriModelDownloadTest: XCTestCase {
    @MainActor
    func testNormalLaunchSchedulesIrodoriModelPreparationBeforeFirstPlayback() throws {
        let delegate = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        // The test host has neither played any speech nor received a StoreKit
        // change with restrictions disabled. It should still warm model identity.
        XCTAssertNotNil(delegate.irodoriModelStartup)
    }

    func testDetailedPrefetchLoggingRequiresExplicitDebugOptIn() throws {
        let name = "prefetch-log-options-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertFalse(IrodoriRuntime.prefetchDetailLoggingEnabled(in: defaults))
        defaults.set(false, forKey: IrodoriRuntime.prefetchDetailLogDisabledKey)
        XCTAssertTrue(IrodoriRuntime.prefetchDetailLoggingEnabled(in: defaults))
        defaults.set(true, forKey: IrodoriRuntime.prefetchDetailLogDisabledKey)
        XCTAssertFalse(IrodoriRuntime.prefetchDetailLoggingEnabled(in: defaults))
    }

    private final class Transport: URLProtocol, @unchecked Sendable {
        struct Scenario {var data:Data;var status=200;var disconnect=false;var ignoreRange=false;var badRange=false;var wrongLength=false;var rejectRange=false}
        static let lock=NSLock()
        static var scenario=Scenario(data:Data())
        static var requests:[URLRequest]=[]
        private let stateLock=NSLock()
        private var stopped=false
        static func configure(_ value:Scenario) {lock.lock();scenario=value;requests=[];lock.unlock()}
        static func recorded()->[URLRequest] {lock.lock();defer {lock.unlock()};return requests}
        override class func canInit(with request:URLRequest)->Bool {
            request.url?.host == "models.test.invalid" ||
                (request.url?.host == "huggingface.co" && request.url?.lastPathComponent == "signed-transfer-fixture.gguf")
        }
        override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
        override func startLoading() {
            Self.lock.lock();let value=Self.scenario;Self.requests.append(request);Self.lock.unlock()
            let raw=request.value(forHTTPHeaderField:"Range") ?? "";let start=Int(raw.replacingOccurrences(of:"bytes=",with:"").replacingOccurrences(of:"-",with:"")) ?? 0
            let offset=value.ignoreRange ? 0 : start
            let payload=Data(value.data.dropFirst(offset));let status=value.rejectRange && start > 0 ? 416 : (value.status == 200 && start > 0 && !value.ignoreRange ? 206 : value.status)
            var headers=["Content-Length":String(payload.count+(value.wrongLength ? 1:0))]
            if status == 206 {headers["Content-Range"]="bytes \(offset+(value.badRange ? 1:0))-\(value.data.count-1)/\(value.data.count)"}
            let response=HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:"HTTP/1.1",headerFields:headers)!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            if value.disconnect {
                client?.urlProtocol(self,didLoad:Data(payload.prefix(16384)))
                DispatchQueue.global().asyncAfter(deadline:.now()+0.2) { [weak self] in
                    guard let self else {return};self.stateLock.lock();let active = !self.stopped;self.stateLock.unlock()
                    if active {self.client?.urlProtocol(self,didFailWithError:URLError(.networkConnectionLost))}
                }
            }
            else {client?.urlProtocol(self,didLoad:payload);client?.urlProtocolDidFinishLoading(self)}
        }
        override func stopLoading() {stateLock.lock();stopped=true;stateLock.unlock()}
    }
    private var root:URL!
    private var bytes:Data!
    private var entry:IrodoriModelCatalog.Entry!
    private let context=IrodoriModelCatalog.Context(runtime:"0.19.0",commit:IrodoriModelCatalog.speechCommit,iosMajor:18,gpuFamily:7)
    override func setUpWithError() throws {
        root=FileManager.default.temporaryDirectory.appendingPathComponent("download-test-"+UUID().uuidString);try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        bytes=IrodoriVoiceRegistrationUITestFixture.gguf(voice:false)+Data(repeating:7,count:65536)
        entry=IrodoriModelCatalog.embedded.models[0];entry.url="https://models.test.invalid/\(entry.revision)/model.gguf";entry.sha256=IrodoriVoiceAssetStore.digest(bytes);entry.bytes=UInt64(bytes.count)
        Transport.configure(.init(data:bytes))
    }
    override func tearDownWithError() throws {try? FileManager.default.removeItem(at:root)}
    private func installer(native:Bool=false,context:IrodoriModelCatalog.Context?=nil)->IrodoriModelInstaller {
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[Transport.self]
        let validator: @Sendable(URL)throws->Void
        if native {validator={try IrodoriModelInstaller.validateNativeFile($0)}}
        else {validator={url in guard try IrodoriGGUF.read(url).strings["general.architecture"] == "irodori-tts" else {throw ModelFailure.format}}}
        return IrodoriModelInstaller(root:root,context:context ?? self.context,approved:[entry],configuration:config,fileValidator:validator)
    }
    private func agreed(_ install:IrodoriModelInstaller) async throws {try await install.agree(entry,key:entry.consentKey)}
    private func catalog()->IrodoriModelCatalog {.init(version:IrodoriModelCatalog.catalogVersion,requirements:IrodoriModelCatalog.embedded.requirements,models:[entry])}
    func testOldRuntimeOrCommitCannotUseUpgradedCatalog() throws {
        let catalog = IrodoriModelCatalog.embedded
        XCTAssertEqual(IrodoriVoiceAssetStore.runtimeVersion, "0.19.0")
        XCTAssertEqual(catalog.requirements.runtime, IrodoriVoiceAssetStore.runtimeVersion)
        XCTAssertEqual(catalog.requirements.speechCommit, "c659394d7bcd912fd7e0c8721c42e3c39e428670")
        try catalog.validate(context: context)
        let oldRuntime = IrodoriModelCatalog.Context(runtime:"0.18.0",commit:context.commit,iosMajor:context.iosMajor,gpuFamily:context.gpuFamily)
        XCTAssertThrowsError(try catalog.validate(context: oldRuntime))
        let oldCommit = IrodoriModelCatalog.Context(runtime:context.runtime,commit:"a72f1bbedd50e293d5b3f4c2bf0fb44ec003227d",iosMajor:context.iosMajor,gpuFamily:context.gpuFamily)
        XCTAssertThrowsError(try catalog.validate(context: oldCommit))
    }

    func testCatalogEmbeddedIsPinnedAndMatchesRuntime() throws {
        let value=IrodoriModelCatalog.embedded;try value.validate(context:context)
        XCTAssertEqual(IrodoriModelCatalog.bundledCommit,IrodoriModelCatalog.speechCommit)
        XCTAssertEqual(value.models[0].bytes,863926048);XCTAssertEqual(value.models[0].revision.count,40)
        XCTAssertNil(IrodoriModelCatalog.publicHTTPS("http://models.example.org/test"))
        XCTAssertNil(IrodoriModelCatalog.publicHTTPS("https://127.0.0.1/model"))
        XCTAssertNil(IrodoriModelCatalog.publicHTTPS("https://user:secret@models.example.org/test"))
        XCTAssertNil(IrodoriModelCatalog.publicHTTPS("https://localhost/model"))
        var unsupported=context;unsupported.gpuFamily=0;XCTAssertThrowsError(try value.validate(context:unsupported))
        unsupported=context;unsupported.iosMajor=15;XCTAssertThrowsError(try value.validate(context:unsupported))
        var bad=value;bad.models[0].sha256=String(repeating:"b",count:64);XCTAssertThrowsError(try bad.validate(context:context))
        bad=value;bad.models[0].format="arbitrary-python";XCTAssertThrowsError(try bad.validate(context:context))
        bad=value;bad.models[0].bytes += 1;XCTAssertThrowsError(try bad.validate(context:context))
        bad=value;bad.requirements.runtime="99.0.0";XCTAssertThrowsError(try bad.validate(context:context))
        bad=value;bad.requirements.speechCommit=String(repeating:"0",count:40);XCTAssertThrowsError(try bad.validate(context:context))
        bad=value;bad.models[0].family="irodori-large";bad.models[0].license.kind="Gemma";XCTAssertThrowsError(try bad.validate(context:context))
    }
    func testVerifiedBytesStillHaveToMatchTheListedModelLayout() async throws {
        bytes = IrodoriVoiceRegistrationUITestFixture.gguf(voice: false, layout: 4)
        entry.bytes = UInt64(bytes.count)
        entry.sha256 = IrodoriVoiceAssetStore.digest(bytes)
        Transport.configure(.init(data: bytes))
        let install = installer()
        try await agreed(install)
        do {
            _ = try await install.download(entry)
            XCTFail("Layout 4 must not be installed as a layout 2 model")
        } catch ModelFailure.format { }
    }

    func testPDDLicenseHeadingDoesNotChangeExistingConsent() throws {
        let entries = IrodoriModelCatalog.embedded.models
        let regular = try XCTUnwrap(entries.first { $0.expectedLayout == 4 })
        XCTAssertEqual(regular.displayedLicenseTitle, regular.license.title)
        for pdd in entries.filter({ $0.pddSteps != nil }) {
            XCTAssertEqual(pdd.license.title, regular.license.title)
            XCTAssertNotEqual(pdd.displayedLicenseTitle, pdd.license.title)
            XCTAssertTrue(pdd.displayedLicenseTitle.contains("Apache-2.0"))
            let originalConsent = IrodoriVoiceAssetStore.digest(Data((pdd.sha256 + "|" + pdd.license.digest).utf8))
            XCTAssertEqual(pdd.consentKey, originalConsent)
        }
    }

    func testV5CatalogAndStepsStaySeparateFromSmallMF() throws {
        let catalog = IrodoriModelCatalog.embedded
        let v5 = try XCTUnwrap(catalog.models.first(where: { $0.family == "irodori-small-v5" }))
        XCTAssertEqual(v5.expectedLayout, 4)
        XCTAssertEqual(v5.bytes, 1114537056)
        XCTAssertEqual(catalog.models.filter { $0.expectedLayout == 2 }.count, 5)
        XCTAssertTrue(catalog.models.filter { $0.expectedLayout == 2 }.allSatisfy { $0.name.hasPrefix("Irodori-TTS v4.1 Small-MF ") })
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 2, v5Steps: 40), 4)
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 5, v5Steps: 40), 4)
        XCTAssertEqual(catalog.models.first(where: { $0.family == "irodori-small-mf-v5" })?.expectedLayout, 5)
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: IrodoriConfiguration.defaultV5Steps), 10)
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: -1), 8)
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: 100), 40)
        XCTAssertEqual(IrodoriConfiguration.playbackSteps(modelLayout: 4, v5Steps: 16), 16)
    }

    func testRemoteOverrideLastValidCacheOfflineAndMalformedFieldIsolation() async throws {
        let store=IrodoriModelCatalogStore(root:root.appendingPathComponent("Catalog"),context:context,embedded:catalog())
        var changed=catalog();changed.models[0].url="https://mirror.example.org/\(entry.sha256)/model.gguf"
        let accepted=await store.accept(try JSONEncoder().encode(changed));XCTAssertTrue(accepted)
        let absent=await store.accept(nil);XCTAssertFalse(absent)
        let invalid=await store.accept(Data("{".utf8));XCTAssertFalse(invalid)
        let retained=await store.catalog();XCTAssertEqual(retained,changed)
        let restarted=IrodoriModelCatalogStore(root:root.appendingPathComponent("Catalog"),context:context,embedded:catalog())
        let offline=await restarted.catalog();XCTAssertEqual(offline,changed)
        let legacy=try JSONDecoder().decode(NovelSpeakerUtility.NovelSpeakerRemoteConfig.self,
            from:Data(#"{"latestVersion":"2.14.1","appStoreWebPageXpath":"ignored","privacyTrackingBlockTargetHostArray":["example.org"],"irodoriModelCatalog":false}"#.utf8))
        XCTAssertEqual(legacy.privacyTrackingBlockTargetHostArray,["example.org"])
        let malformed=await store.accept(legacy.irodoriModelCatalogData);XCTAssertFalse(malformed)
        let data=try JSONSerialization.data(withJSONObject:["irodoriModelCatalog":JSONSerialization.jsonObject(with:JSONEncoder().encode(changed))])
        let config=try JSONDecoder().decode(NovelSpeakerUtility.NovelSpeakerRemoteConfig.self,from:data)
        let valid=await store.accept(config.irodoriModelCatalogData);XCTAssertTrue(valid)
        let old=root.appendingPathComponent("existing-model.gguf");try Data("keep".utf8).write(to:old)
        var disabled=changed;disabled.models=[]
        let emptyAccepted=await store.accept(try JSONEncoder().encode(disabled));XCTAssertTrue(emptyAccepted)
        let empty=await store.catalog();XCTAssertTrue(empty.models.isEmpty)
        XCTAssertEqual(try Data(contentsOf:old),Data("keep".utf8))
    }
    private func awaitValue(_ value:Bool)->Bool {value}
    func testSuccessSeparateStorageExplicitSelectionAndOfflineReuse() async throws {
        let install=installer();try await agreed(install)
        let old=root.appendingPathComponent("old-model.gguf");try Data("keep".utf8).write(to:old)
        let before=IrodoriConfiguration.current
        let url=try await install.download(entry)
        XCTAssertEqual(try root.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup,true)
        XCTAssertEqual(try Data(contentsOf:url),bytes);XCTAssertEqual(try Data(contentsOf:old),Data("keep".utf8))
        XCTAssertEqual(IrodoriConfiguration.current.model,before.model)
        XCTAssertEqual(IrodoriConfiguration.current.reference,before.reference)
        XCTAssertEqual(IrodoriConfiguration.current.revision,before.revision)
        Transport.configure(.init(data:Data(),status:404))
        let offline=try await install.download(entry);XCTAssertEqual(offline,url);XCTAssertEqual(Transport.recorded().count,0)
        let verified=try await install.verifyInstalled(entry);XCTAssertEqual(verified,url)
    }
    func testDisconnectPersistsPartialAndResumesAcrossInstallerRestart() async throws {
        var install=installer();try await agreed(install)
        Transport.configure(.init(data:bytes,disconnect:true))
        do {_ = try await install.download(entry);XCTFail("disconnect") } catch {}
        let part=root.appendingPathComponent("ModelDownloads/\(entry.sha256).part")
        let count=(try FileManager.default.attributesOfItem(atPath:part.path)[.size] as! NSNumber).uint64Value;XCTAssertGreaterThan(count,0);XCTAssertLessThan(count,entry.bytes)
        install=installer();Transport.configure(.init(data:bytes))
        let url=try await install.download(entry);XCTAssertEqual(try Data(contentsOf:url),bytes)
        XCTAssertEqual(Transport.recorded().first?.value(forHTTPHeaderField:"Range"),"bytes=\(count)-")
    }
    func testServerIgnoringRangeRestartsSafely() async throws {
        let install=installer();try await agreed(install)
        let stage=root.appendingPathComponent("ModelDownloads");try FileManager.default.createDirectory(at:stage,withIntermediateDirectories:true)
        try bytes.prefix(1234).write(to:stage.appendingPathComponent(entry.sha256+".part"))
        Transport.configure(.init(data:bytes,ignoreRange:true))
        let url=try await install.download(entry);XCTAssertEqual(try Data(contentsOf:url),bytes)
    }
    func test404HashSizeAndFormatFailuresKeepOldModel() async throws {
        let old=root.appendingPathComponent("old.gguf");try Data("old".utf8).write(to:old)
        let install=installer();try await agreed(install)
        for value in [Transport.Scenario(data:bytes,status:404),.init(data:Data(repeating:0,count:bytes.count)),.init(data:bytes,wrongLength:true)] {
            Transport.configure(value)
            do {_ = try await install.download(entry);XCTFail("invalid transfer") } catch {}
            XCTAssertEqual(try Data(contentsOf:old),Data("old".utf8));let installed=await install.installed(entry);XCTAssertNil(installed)
        }
        Transport.configure(.init(data:bytes))
        let native=installer(native:true);try await agreed(native)
        do {_ = try await native.download(entry);XCTFail("synthetic model lacks required native layout") } catch {}
        XCTAssertEqual(try Data(contentsOf:old),Data("old".utf8))
    }
    func testWrongContentRangeAndInvalidLicenseNeedNoSelectionChange() async throws {
        let install=installer();try await agreed(install)
        let stage=root.appendingPathComponent("ModelDownloads");try FileManager.default.createDirectory(at:stage,withIntermediateDirectories:true)
        let part=stage.appendingPathComponent(entry.sha256+".part");try bytes.prefix(1234).write(to:part)
        Transport.configure(.init(data:bytes,badRange:true))
        do {_ = try await install.download(entry);XCTFail("wrong range") } catch {}
        XCTAssertEqual(try Data(contentsOf:part),Data(bytes.prefix(1234)))
        var revised=entry!;revised.license.text += "\n条件の更新。"
        XCTAssertNotEqual(revised.consentKey,entry.consentKey)
        let agreedBefore=await install.hasConsent(revised);XCTAssertFalse(agreedBefore)
        do {_ = try await install.download(revised);XCTFail("new terms require explicit consent") } catch {}
        try await install.agree(revised,key:revised.consentKey)
        let now=await install.hasConsent(revised);XCTAssertTrue(now)
    }
    func testCatalogIgnoresLegacyAppVersionFields() throws {
        let catalog = IrodoriModelCatalog.embedded
        let data = try JSONEncoder().encode(catalog)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var requirements = try XCTUnwrap(raw["requirements"] as? [String: Any])
        XCTAssertNil(requirements["minimumApp"])
        XCTAssertNil(requirements["maximumApp"])
        requirements["minimumApp"] = "2.14.1"
        requirements["maximumApp"] = "2.14.1"
        raw["requirements"] = requirements
        let decoded = try JSONDecoder().decode(IrodoriModelCatalog.self, from: JSONSerialization.data(withJSONObject: raw))
        XCTAssertEqual(decoded, catalog)
        try decoded.validate(context: context)
    }

    func testUnsupportedRuntimeDoesNotFetch() async throws {
        let install=installer(context:.init(runtime:"99.0.0",commit:IrodoriModelCatalog.speechCommit))
        do {try await agreed(install);XCTFail("unsupported runtime") } catch {}
        XCTAssertEqual(Transport.recorded().count,0)
    }
    func testCancellationRetainsPartialForLaterResume() async throws {
        let install=installer();try await agreed(install)
        Transport.configure(.init(data:bytes,disconnect:true))
        let model=entry!
        let task=Task {try await install.download(model)}
        let part=root.appendingPathComponent("ModelDownloads/\(entry.sha256).part")
        var saved:UInt64=0
        for _ in 0..<100 {
            saved=(try? FileManager.default.attributesOfItem(atPath:part.path)[.size] as? NSNumber)?.uint64Value ?? 0
            if saved > 0 {break};try await Task.sleep(nanoseconds:2_000_000)
        }
        XCTAssertGreaterThan(saved,0);task.cancel()
        do {_ = try await task.value;XCTFail("cancelled") } catch {}
        Transport.configure(.init(data:bytes))
        let completed=try await installer().download(entry)
        XCTAssertEqual(try Data(contentsOf:completed),bytes)
    }
    @available(iOS 16, *)
    @MainActor func testModelListStateChangesRequireExplicitAdoptionAndProtectSelection() async throws {
        var v5 = try XCTUnwrap(IrodoriModelCatalog.embedded.models.first { $0.expectedLayout == 4 })
        bytes = IrodoriVoiceRegistrationUITestFixture.gguf(voice: false, layout: 4) + Data(repeating: 7, count: 65536)
        v5.url = "https://models.test.invalid/\(v5.revision)/model.gguf"
        v5.sha256 = IrodoriVoiceAssetStore.digest(bytes)
        v5.bytes = UInt64(bytes.count)
        entry = v5
        Transport.configure(.init(data: bytes))
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var configuration = IrodoriConfiguration.current; configuration.model = "other-unit-model.gguf"; configuration.save()
        let install = installer()
        let store = IrodoriModelCatalogStore(root: root.appendingPathComponent("state-catalog"), context: context, embedded: catalog())
        let model = IrodoriModelCatalogViewModel(store: store, installer: install, context: context, approved: [entry])
        func wait(_ predicate: () -> Bool) async throws {
            for _ in 0..<200 { if predicate() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
            XCTFail("model state did not settle")
        }
        model.load(); try await wait { model.entries.count == 1 }
        XCTAssertTrue(model.downloaded.isEmpty); XCTAssertNil(model.selectedID)
        model.download(entry, agree: true)
        XCTAssertEqual(model.downloadingID, entry.id)
        try await wait { !model.busy }
        XCTAssertTrue(model.downloaded.contains(entry.id)); XCTAssertNil(model.selectedID)
        XCTAssertEqual(IrodoriConfiguration.current.model, "other-unit-model.gguf")
        model.use(entry); try await wait { !model.busy }
        XCTAssertEqual(model.selectedID, entry.id)
        model.remove(entry); try await wait { !model.busy }
        XCTAssertTrue(model.downloaded.contains(entry.id))
        configuration = IrodoriConfiguration.current; configuration.model = "other-unit-model.gguf"; configuration.save()
        model.load(); try await wait { model.selectedID == nil }
        model.remove(entry); try await wait { !model.busy }
        XCTAssertFalse(model.downloaded.contains(entry.id))
    }
    func testReceiptDisplayDeleteAndProtectionKeepOtherFiles() async throws {
        let install = installer(); try await agreed(install)
        let file = try await install.download(entry)
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        let relative = try await install.relativePath(for: file)
        let label = await install.displayName(for: relative); XCTAssertEqual(label, entry.name)
        var selected = IrodoriConfiguration.current; selected.model = relative; selected.save()
        do { try await install.removeDownloaded(entry); XCTFail("current model removed") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        selected.model = "another-model.gguf"; selected.save()
        let voice = root.appendingPathComponent("untouched.voice.gguf"); try Data("keep".utf8).write(to: voice)
        let partial = root.appendingPathComponent("ModelDownloads/" + entry.sha256 + ".part")
        try Data("partial".utf8).write(to: partial)
        try await install.removeDownloaded(entry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        let installed = await install.installed(entry); XCTAssertNil(installed)
        XCTAssertEqual(try Data(contentsOf: voice), Data("keep".utf8))
        let consent = await install.hasConsent(entry); XCTAssertTrue(consent)
        XCTAssertEqual(IrodoriConfiguration.current.model, "another-model.gguf")
    }
    func testDeleteRejectsTamperedReceiptAndSymlinkWithoutTouchingTarget() async throws {
        let install = installer(); try await agreed(install)
        let file = try await install.download(entry)
        let victim = root.appendingPathComponent("keep.gguf"); try Data("keep".utf8).write(to: victim)
        let receipt = root.appendingPathComponent("ModelReceipts/" + entry.sha256 + ".json")
        let original = try Data(contentsOf: receipt)
        try JSONEncoder().encode(["sha256": entry.sha256, "filename": "../keep.gguf"]).write(to: receipt)
        do { try await install.removeDownloaded(entry); XCTFail("tampered path accepted") } catch {}
        XCTAssertEqual(try Data(contentsOf: victim), Data("keep".utf8)); XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try original.write(to: receipt); try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: victim)
        do { try await install.removeDownloaded(entry); XCTFail("symlink accepted") } catch {}
        XCTAssertEqual(try Data(contentsOf: victim), Data("keep".utf8))
    }
    func testManualDisplayDoesNotInventCatalogNameOrShowUUID() async throws {
        let install = installer()
        let file = root.appendingPathComponent(UUID().uuidString + ".gguf")
        try Data("not a model".utf8).write(to: file)
        let name = await install.displayName(for: file.lastPathComponent)
        XCTAssertFalse(name.contains(file.deletingPathExtension().lastPathComponent))
        XCTAssertFalse(name.contains("Q4_K"))
        let named = root.appendingPathComponent("my-model.gguf"); try Data("invalid".utf8).write(to: named)
        let label = await install.displayName(for: named.lastPathComponent); XCTAssertEqual(label, "my-model")
    }
    func testDeletionRefusesDuringTransfer() async throws {
        let install = installer(); try await agreed(install)
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var entered = false
            func first() -> Bool { lock.lock(); defer { lock.unlock() }; if entered { return false }; entered = true; return true }
        }
        let receiving = expectation(description: "transfer entered")
        let gate = DispatchSemaphore(value: 0), once = Once()
        let task = Task { try await install.download(entry) { _ in
            if once.first() { receiving.fulfill(); _ = gate.wait(timeout: .now() + 5) }
        } }
        await fulfillment(of: [receiving], timeout: 3)
        do { try await install.removeDownloaded(entry); XCTFail("active download removed") } catch {}
        gate.signal(); _ = try await task.value
        let installed = await install.installed(entry); XCTAssertNotNil(installed)
    }
    func testEmbeddedQuantizationsAndExactRemoteAllowlist() throws {
        let catalog = IrodoriModelCatalog.embedded
        XCTAssertEqual(catalog.models.map(\.id), ["irodori-small-mf-v4.1-q4_k", "irodori-small-mf-v4.1-q5_k", "irodori-small-mf-v4.1-q6_k", "irodori-small-mf-v4.1-q8_0", "irodori-small-mf-v4.1-f16", "irodori-small-pdd4-v5-q8_0", "irodori-small-pdd2-v5-q8_0", "irodori-small-v5-q4_k", "irodori-small-mf-v5-q8_0"])
        XCTAssertEqual(catalog.models.map(\.bytes), [863926048, 949728032, 1040893024, 1207133984, 1920321792, 1759757216, 1759669920, 1114537056, 1647491296])
        try catalog.validate(context: context)
        for index in catalog.models.indices {
            var mirror = catalog; mirror.models[index].url = "https://mirror.example.org/\(mirror.models[index].sha256)/model.gguf"
            try mirror.validate(context: context)
            var changed = catalog; changed.models[index].sha256 = String(repeating: "b", count: 64)
            XCTAssertThrowsError(try changed.validate(context: context))
            changed = catalog; changed.models[index].bytes += 1
            XCTAssertThrowsError(try changed.validate(context: context))
            changed = catalog; changed.models[index].id += "-unknown"
            XCTAssertThrowsError(try changed.validate(context: context))
            changed = catalog; changed.models[index].revision = String(repeating: "a", count: 40)
            XCTAssertThrowsError(try changed.validate(context: context))
        }
    }
    @MainActor func testOnlyV5IsOfferedForNewDownloadButInstalledV41IsRetained() throws {
        guard #available(iOS 16, *) else { throw XCTSkip("The model list requires iOS 16") }
        let model = IrodoriModelCatalogViewModel(context: context)
        model.entries = IrodoriModelCatalog.embedded.models
        let legacy = try XCTUnwrap(model.entries.first { $0.expectedLayout == 2 })
        let v5 = ["irodori-small-pdd4-v5-q8_0", "irodori-small-pdd2-v5-q8_0", "irodori-small-v5-q4_k"]
        XCTAssertEqual(model.availableEntries.map(\.id), v5)
        XCTAssertTrue(model.downloadedEntries.isEmpty)
        model.downloaded.insert(legacy.id)
        XCTAssertEqual(model.downloadedEntries.map(\.id), [legacy.id])
        XCTAssertEqual(model.availableEntries.map(\.id), v5)
        model.downloaded.remove(legacy.id)
        XCTAssertFalse((model.availableEntries + model.downloadedEntries).contains(legacy))
        let mf = try XCTUnwrap(model.entries.first { $0.expectedLayout == 5 })
        model.downloaded.insert(mf.id)
        XCTAssertEqual(model.downloadedEntries.map(\.id), [mf.id])
        XCTAssertEqual(model.availableEntries.map(\.id), v5)
    }
    func testOldCatalogCannotHideNewBundledQuantizations() async throws {
        let directory = root.appendingPathComponent("old-catalog")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var old = IrodoriModelCatalog.embedded; old.version = 1; old.models = [old.models[0]]
        try JSONEncoder().encode(old).write(to: directory.appendingPathComponent("valid-catalog.json"))
        let store = IrodoriModelCatalogStore(root: directory, context: context)
        let value = await store.catalog(); XCTAssertEqual(value.models.map(\.id), IrodoriModelCatalog.embedded.models.map(\.id))
        let accepted = await store.accept(try JSONEncoder().encode(old)); XCTAssertFalse(accepted)
        let retained = await store.catalog(); XCTAssertEqual(retained.models.map(\.id), IrodoriModelCatalog.embedded.models.map(\.id))
    }
    private func signedFixtureEntry() throws -> IrodoriModelCatalog.Entry {
        var example = try XCTUnwrap(IrodoriModelCatalog.embedded.models.first { $0.pddSteps == 4 })
        example.id = "signed-test-pdd4"
        example.sha256 = String(repeating: "a", count: 64)
        return example
    }

    private func signedEnvelope(_ models: [IrodoriModelCatalog.Entry], sequence: UInt64,
                                key: Curve25519.Signing.PrivateKey,
                                requirements: IrodoriModelCatalog.Requirements = IrodoriModelCatalog.embedded.requirements) throws -> Data {
        let catalog = IrodoriSignedModelAdditions(version: 1, sequence: sequence, requirements: requirements, models: models)
        let payload = try JSONEncoder().encode(catalog)
        let signature = try key.signature(for: IrodoriSignedModelAdditions.domain + payload)
        return try JSONEncoder().encode(IrodoriSignedModelAdditions.Envelope(payload: payload, signature: signature))
    }

    func testSignedAdditionsRejectTamperingRollbackAndUnknownFormats() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let install = IrodoriModelInstaller(root: root, context: context, signingKey: key.publicKey.rawRepresentation)
        let sample = try signedFixtureEntry()
        let accepted = await install.acceptSignedAdditions(try signedEnvelope([sample], sequence: 2, key: key))
        XCTAssertTrue(accepted)
        let unsigned = await install.acceptSignedAdditions(try JSONEncoder().encode([sample]))
        XCTAssertFalse(unsigned)
        let stale = await install.acceptSignedAdditions(try signedEnvelope([], sequence: 1, key: key))
        XCTAssertFalse(stale)
        let sameSequenceReplacement = await install.acceptSignedAdditions(try signedEnvelope([], sequence: 2, key: key))
        XCTAssertFalse(sameSequenceReplacement)
        let wrongKey = await install.acceptSignedAdditions(try signedEnvelope([], sequence: 3, key: .init()))
        XCTAssertFalse(wrongKey)
        let wrongRuntime = await install.acceptSignedAdditions(try signedEnvelope([], sequence: 3, key: key,
            requirements: .init(runtime: "0.99.0", speechCommit: context.commit)))
        XCTAssertFalse(wrongRuntime)
        var altered = sample; altered.format = "gguf-future"
        let unsupported = await install.acceptSignedAdditions(try signedEnvelope([altered], sequence: 3, key: key))
        XCTAssertFalse(unsupported)
        altered = sample; altered.url = altered.url.replacingOccurrences(of: altered.revision, with: "main")
        let mutableURL = await install.acceptSignedAdditions(try signedEnvelope([altered], sequence: 3, key: key))
        XCTAssertFalse(mutableURL)
        altered = sample; altered.name = "Different name, same ID and hash"
        let replacement = await install.acceptSignedAdditions(try signedEnvelope([altered], sequence: 3, key: key))
        XCTAssertFalse(replacement)
        altered = sample; altered.sha256 = IrodoriRuntime.pdd4CPUModelSHA256
        let duplicatesBuiltIn = await install.acceptSignedAdditions(try signedEnvelope([altered], sequence: 3, key: key))
        XCTAssertFalse(duplicatesBuiltIn)
        let restarted = IrodoriModelInstaller(root: root, context: context, signingKey: key.publicKey.rawRepresentation)
        let offers = await restarted.signedEntries()
        XCTAssertEqual(offers.available, [sample])
    }

    func testSignedRefreshCannotReplaceCatalogWhileItsDownloadIsRunning() async throws {
        let key = Curve25519.Signing.PrivateKey()
        var sample = try signedFixtureEntry()
        sample.filename = "signed-transfer-fixture.gguf"
        sample.url = "https://huggingface.co/\(sample.repository)/resolve/\(sample.revision)/\(sample.filename)"
        sample.bytes = UInt64(bytes.count)
        sample.sha256 = IrodoriVoiceAssetStore.digest(bytes)
        let descriptor = sample
        let server = URLSessionConfiguration.ephemeral; server.protocolClasses = [Transport.self]
        Transport.configure(.init(data: bytes, disconnect: true))
        let install = IrodoriModelInstaller(root: root, context: context, configuration: server, signingKey: key.publicKey.rawRepresentation)
        let accepted = await install.acceptSignedAdditions(try signedEnvelope([descriptor], sequence: 1, key: key))
        XCTAssertTrue(accepted)
        try await install.agree(descriptor, key: descriptor.consentKey)
        let receiving = expectation(description: "signed transfer entered")
        let gate = DispatchSemaphore(value: 0)
        let update = try signedEnvelope([], sequence: 2, key: key)
        final class First: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            func take() -> Bool { lock.lock(); defer { lock.unlock() }; if entered { return false }; entered = true; return true }
        }
        let first = First()
        let task = Task { try await install.download(descriptor) { _ in
            if first.take() { receiving.fulfill(); _ = gate.wait(timeout: .now() + 4) }
        } }
        await fulfillment(of: [receiving], timeout: 3)
        let interruptedUpdate = await install.acceptSignedAdditions(update)
        XCTAssertFalse(interruptedUpdate)
        let whileBusy = await install.signedEntries()
        XCTAssertEqual(whileBusy.available, [descriptor])
        gate.signal()
        // Mock response deliberately stops before completing.
        do { _ = try await task.value; XCTFail("Interrupted mock transfer unexpectedly succeeded") } catch {}
        let afterTransfer = await install.acceptSignedAdditions(update)
        XCTAssertTrue(afterTransfer)
    }

    func testSignedPDDAdditionInstallsAndRemainsUsableAfterRemovalFromList() async throws {
        let fixture = URL(fileURLWithPath: "/tmp/koto-pdd-port/native-fixtures/pdd4.gguf")
        guard FileManager.default.isReadableFile(atPath: fixture.path) else { throw XCTSkip("Local PDD Q8_0 fixture required") }
        let key = Curve25519.Signing.PrivateKey()
        var cpuContext = context; cpuContext.gpuFamily = 0; cpuContext.isMFCPUProbe = true
        let install = IrodoriModelInstaller(root: root, context: cpuContext, signingKey: key.publicKey.rawRepresentation)
        let staging = root.appendingPathComponent("ModelDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let scratch = staging.appendingPathComponent("new-model.gguf")
        try FileManager.default.copyItem(at: fixture.resolvingSymlinksInPath(), to: scratch)
        // A different hash exercising the external-ID path, with unchanged weights.
        let writer = try FileHandle(forWritingTo: scratch)
        try writer.seekToEnd(); try writer.write(contentsOf: Data([0])); try writer.close()
        var entry = try signedFixtureEntry()
        entry.bytes += 1
        entry.sha256 = try IrodoriVoiceAssetStore.streamHash(scratch, maximum: entry.bytes)
        try FileManager.default.moveItem(at: scratch, to: staging.appendingPathComponent(entry.sha256 + ".part"))
        let actualEntry = entry
        let accepted = await install.acceptSignedAdditions(try signedEnvelope([actualEntry], sequence: 1, key: key))
        XCTAssertTrue(accepted)
        try await install.agree(actualEntry, key: actualEntry.consentKey)
        let obtained = try await install.download(actualEntry)
        let relative = try await install.relativePath(for: obtained)
        let retired = await install.acceptSignedAdditions(try signedEnvelope([], sequence: 2, key: key))
        XCTAssertTrue(retired)

        let restarted = IrodoriModelInstaller(root: root, context: cpuContext, signingKey: key.publicKey.rawRepresentation)
        let offers = await restarted.signedEntries()
        XCTAssertTrue(offers.available.isEmpty)
        XCTAssertEqual(offers.installed, [actualEntry])
        let selected = await restarted.signedPlaybackEntry(forHash: actualEntry.sha256, selectedPath: relative)
        XCTAssertEqual(selected, actualEntry)
        let designEntry = await restarted.selectedPDDEntry(path: relative)
        XCTAssertEqual(designEntry, actualEntry)
        let verified = try await restarted.verifyInstalled(actualEntry)
        XCTAssertEqual(verified, obtained.resolvingSymlinksInPath())
        var wrongFamily = actualEntry
        wrongFamily.family = "irodori-small-pdd2-v5"
        XCTAssertThrowsError(try IrodoriModelInstaller.validateSignedFile(verified, entry: wrongFamily))
        var engine: OpaquePointer?
        var plan: OpaquePointer?
        var samples: UnsafeMutablePointer<Float>?
        var count = 0
        defer { nsirodori_cpu_free_pcm(samples); nsirodori_cpu_discard(plan); nsirodori_cpu_close(engine) }
        XCTAssertEqual(nsirodori_cpu_open(verified.path, &engine), NSIrodoriCPUOK)
        XCTAssertEqual(nsirodori_cpu_prepare_caption(engine, "明るい声", "今日はよく晴れています。", 42, 0, nil, nil, &plan), NSIrodoriCPUOK)
        XCTAssertEqual(nsirodori_cpu_render(engine, plan, nil, nil, &samples, &count), NSIrodoriCPUOK)
        XCTAssertGreaterThan(count, 0)
    }

    func testCompletedPDDDownloadsPassProductionValidationAndPublishReceipts() async throws {
        let fixtures = URL(fileURLWithPath: "/tmp/koto-pdd-port/native-fixtures")
        let candidates = IrodoriModelCatalog.embedded.models.compactMap { entry in
            entry.pddSteps.map { (entry, fixtures.appendingPathComponent("pdd\($0).gguf")) }
        }
        guard candidates.count == 2, candidates.allSatisfy({ FileManager.default.isReadableFile(atPath: $0.1.path) }) else {
            throw XCTSkip("Local PDD Q8_0 fixtures required")
        }
        let staging = root.appendingPathComponent("ModelDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for (entry, file) in candidates {
            var route = context
            if entry.pddSteps == 4 {
                route.gpuFamily = 0
                route.isMFCPUProbe = true
            }
            let install = IrodoriModelInstaller(root: root, context: route)
            try await install.agree(entry, key: entry.consentKey)
            let part = staging.appendingPathComponent(entry.sha256 + ".part")
            try FileManager.default.copyItem(at: file.resolvingSymlinksInPath(), to: part)
            let final = try await install.download(entry)
            let verified = try await install.verifyInstalled(entry)
            XCTAssertEqual(final.resolvingSymlinksInPath(), verified)
            XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        }
    }

    func testExistingV5MFNativeModelCapabilities() throws {
        let file = URL(fileURLWithPath: "/tmp/Task2IrodoriV5MF.gguf")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Dedicated local v5 Small-MF fixture required") }
        let model = try XCTUnwrap(IrodoriModelCatalog.embedded.models.first { $0.expectedLayout == 5 })
        XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(file, maximum: model.bytes), model.sha256)
        try IrodoriModelInstaller.validateNativeFile(file)
        let capabilities = try IrodoriVoiceCapabilities.inspect(model: file)
        XCTAssertEqual(capabilities.defaultSteps, 4)
        XCTAssertTrue(capabilities.requiresDifferentModelForVoiceDesign)
        XCTAssertFalse(capabilities.caption)
        XCTAssertFalse(capabilities.withoutReference)
    }
    func testExistingExpandedModelsPinnedHashAndNativeMetadataWithoutLoadingWeights() async throws {
        let root = URL(fileURLWithPath: "/tmp/Task2IrodoriCatalogModels")
        guard FileManager.default.fileExists(atPath: root.path) else { throw XCTSkip("Dedicated local model fixtures required") }
        let before = await IrodoriRuntime.shared.modelSnapshot()
        for entry in IrodoriModelCatalog.embedded.models where entry.expectedLayout == 2 && !entry.id.contains("q5_k") && !entry.id.contains("q6_k") {
            let file = root.appendingPathComponent(entry.filename)
            let size = try FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path)[.size] as? NSNumber
            XCTAssertEqual(size?.uint64Value, entry.bytes)
            XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(file, maximum: entry.bytes), entry.sha256)
            try IrodoriModelInstaller.validateNativeFile(file)
            let metadata = try IrodoriGGUF.read(file)
            XCTAssertEqual(metadata.strings["general.architecture"], "irodori-tts")
            XCTAssertEqual(metadata.integers["speech.layout"], 2)
        }
        let after = await IrodoriRuntime.shared.modelSnapshot()
        XCTAssertEqual(before.loads, after.loads); XCTAssertEqual(before.loaded, after.loaded)
    }
    func testExistingPinnedQ4NativeMetadataSizeAndHashWithoutLoadingWeights() async throws {
        let file=FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriNativeTestModel.gguf")
        guard FileManager.default.fileExists(atPath:file.path) else {throw XCTSkip("Existing permitted dedicated-simulator fixture required")}
        let before=await IrodoriRuntime.shared.modelSnapshot()
        let known=IrodoriModelCatalog.embedded.models[0]
        let size=try FileManager.default.attributesOfItem(atPath:file.resolvingSymlinksInPath().path)[.size] as? NSNumber
        XCTAssertEqual(size?.uint64Value,known.bytes)
        XCTAssertEqual(try IrodoriVoiceAssetStore.streamHash(file,maximum:known.bytes),known.sha256)
        try IrodoriModelInstaller.validateNativeFile(file)
        let after=await IrodoriRuntime.shared.modelSnapshot();XCTAssertEqual(after.loads,before.loads);XCTAssertFalse(after.loaded)
    }

    func test416RetriesFullOnceAndRejectsSymlinkPartial() async throws {
        let install=installer();try await agreed(install)
        let stage=root.appendingPathComponent("ModelDownloads");try FileManager.default.createDirectory(at:stage,withIntermediateDirectories:true)
        let part=stage.appendingPathComponent(entry.sha256+".part");try bytes.prefix(1000).write(to:part)
        Transport.configure(.init(data:bytes,rejectRange:true))
        let url=try await install.download(entry);XCTAssertEqual(try Data(contentsOf:url),bytes);XCTAssertEqual(Transport.recorded().count,2)
        try FileManager.default.removeItem(at:root.appendingPathComponent("ModelReceipts"))
        let old=root.appendingPathComponent("preserved.gguf");try Data("keep".utf8).write(to:old)
        try FileManager.default.createSymbolicLink(at:part,withDestinationURL:old)
        do {_ = try await install.download(entry);XCTFail("symlink partial") } catch {}
        XCTAssertEqual(try Data(contentsOf:old),Data("keep".utf8))
    }
    func testCorruptCachedCatalogFallsBackToEmbedded() async throws {
        let directory=root.appendingPathComponent("Catalog");try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try Data("not-json".utf8).write(to:directory.appendingPathComponent("valid-catalog.json"))
        let store=IrodoriModelCatalogStore(root:directory,context:context,embedded:catalog())
        let value=await store.catalog();XCTAssertEqual(value,catalog())
        var changed=catalog();changed.requirements.runtime="99.0.0"
        let accepted=await store.accept(try JSONEncoder().encode(changed));XCTAssertFalse(accepted)
        let retained=await store.catalog();XCTAssertEqual(retained,catalog())
    }

    func testCorruptInstalledCopyIsKeptAndReplacementUsesDifferentPath() async throws {
        let install=installer();try await agreed(install)
        let first=try await install.download(entry)
        let corrupt=Data(repeating:0,count:bytes.count);try corrupt.write(to:first)
        let second=try await install.download(entry)
        XCTAssertNotEqual(first,second)
        XCTAssertEqual(try Data(contentsOf:first),corrupt)
        XCTAssertEqual(try Data(contentsOf:second),bytes)
        let selected=try await install.verifyInstalled(entry);XCTAssertEqual(selected,second)
    }

}
#endif

#if targetEnvironment(simulator)
extension IrodoriModelDownloadTest {
    func testFirstVerifiedDownloadSelectsAndAdditionalDownloadKeepsSelection() async throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var configuration = IrodoriConfiguration.current; configuration.model = ""; configuration.reference = "keep-reference"; configuration.instructions = "keep-instructions"; configuration.save()
        let install = installer(); try await agreed(install)
        let url = try await install.download(entry, selectIfUnconfigured: true)
        let relative = try await install.relativePath(for: url)
        XCTAssertEqual(IrodoriConfiguration.current.model, relative)
        XCTAssertEqual(IrodoriConfiguration.current.reference, "keep-reference")
        XCTAssertEqual(IrodoriConfiguration.current.instructions, "keep-instructions")
        configuration = IrodoriConfiguration.current; configuration.model = "chosen-other.gguf"; configuration.save()
        _ = try await install.download(entry, selectIfUnconfigured: true)
        XCTAssertEqual(IrodoriConfiguration.current.model, "chosen-other.gguf")
    }
    func testUserSelectionDuringVerificationWinsOverAutomaticSelection() async throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var initial = IrodoriConfiguration.current; initial.model = ""; initial.save()
        let session = URLSessionConfiguration.ephemeral; session.protocolClasses = [Transport.self]
        let install = IrodoriModelInstaller(root: root, context: context, approved: [entry], configuration: session, fileValidator: { url in
            _ = try IrodoriGGUF.read(url)
            var manual = IrodoriConfiguration.current; manual.model = "user-selected-during-download.gguf"; manual.save()
        })
        try await agreed(install)
        _ = try await install.download(entry, selectIfUnconfigured: true)
        XCTAssertEqual(IrodoriConfiguration.current.model, "user-selected-during-download.gguf")
    }
    func testFailedValidationAndCancelledDownloadDoNotSelect() async throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var initial = IrodoriConfiguration.current; initial.model = ""; initial.save()
        let session = URLSessionConfiguration.ephemeral; session.protocolClasses = [Transport.self]
        let install = IrodoriModelInstaller(root: root, context: context, approved: [entry], configuration: session, fileValidator: { _ in throw ModelFailure.format })
        try await agreed(install)
        do { _ = try await install.download(entry, selectIfUnconfigured: true); XCTFail("Invalid file selected") } catch {}
        XCTAssertTrue(IrodoriConfiguration.current.model.isEmpty)
        let normal = installer(); try await agreed(normal)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await normal.download(self.entry, selectIfUnconfigured: true)
        }
        do { _ = try await task.value; XCTFail("Cancelled download selected") } catch {}
        XCTAssertTrue(IrodoriConfiguration.current.model.isEmpty)
    }
    func testConcurrentFirstSelectionHasOnlyOneWinner() throws {
        let previous = UserDefaults.standard.object(forKey: "IrodoriConfiguration")
        defer { if let previous { UserDefaults.standard.set(previous, forKey: "IrodoriConfiguration") } else { UserDefaults.standard.removeObject(forKey: "IrodoriConfiguration") } }
        var initial = IrodoriConfiguration.current; initial.model = ""; initial.save()
        let results = WinnerCounter()
        DispatchQueue.concurrentPerform(iterations: 20) { index in
            if IrodoriConfiguration.selectFirstDownloadedModelIfUnselected("verified-\(index).gguf") { results.increment() }
        }
        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(IrodoriConfiguration.current.model.isEmpty)
    }
    private final class WinnerCounter: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
}
#endif
