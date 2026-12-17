#if !os(watchOS) && !targetEnvironment(macCatalyst)
import Foundation
import SwiftUI

typealias ModelFailure = IrodoriModelCatalog.Failure

/// Per-transfer serial delegate writes chunks to a private partial file. It never selects a model.
private final class IrodoriModelTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let entry: IrodoriModelCatalog.Entry
    let part: URL
    let offset: UInt64
    let configuration: URLSessionConfiguration
    let progress: @Sendable (UInt64) -> Void
    private var continuation: CheckedContinuation<Void,Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var file: FileHandle?
    private var received: UInt64 = 0
    private var failure: Error?
    private var redirects=0
    private var lastProgress:TimeInterval=0
    private let lock=NSLock()
    private var cancelled=false
    init(entry: IrodoriModelCatalog.Entry, part: URL, offset: UInt64, configuration: URLSessionConfiguration, progress: @escaping @Sendable(UInt64)->Void) {
        self.entry=entry;self.part=part;self.offset=offset;self.configuration=configuration;self.progress=progress
    }
    func cancel() {lock.lock();cancelled=true;let task=task;lock.unlock();task?.cancel()}
    func run() async throws {
        try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                self.continuation=continuation
                let queue=OperationQueue();queue.maxConcurrentOperationCount=1
                let session=URLSession(configuration:configuration,delegate:self,delegateQueue:queue);self.session=session
                var request=URLRequest(url:URL(string:entry.url)!);request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
                if offset > 0 {request.setValue("bytes=\(offset)-",forHTTPHeaderField:"Range")}
                let task=session.dataTask(with:request)
                lock.lock();self.task=task;let cancelled=cancelled;lock.unlock()
                task.resume();if cancelled {task.cancel()}
            }
        },onCancel:{self.cancel()})
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping(URLRequest?)->Void) {
        redirects += 1
        guard redirects <= 8,let url=request.url,IrodoriModelCatalog.publicHTTPS(url.absoluteString) != nil else {failure=ModelFailure.invalidCatalog;completionHandler(nil);task.cancel();return}
        if entry.id.hasPrefix("signed-"), let host = url.host?.lowercased(),
           host != "huggingface.co", !host.hasSuffix(".huggingface.co"), !host.hasSuffix(".hf.co") {
            failure = ModelFailure.invalidCatalog
            completionHandler(nil)
            task.cancel()
            return
        }
        var next=request;next.setValue(nil,forHTTPHeaderField:"Authorization");next.setValue(nil,forHTTPHeaderField:"Cookie");next.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        if offset > 0 {next.setValue("bytes=\(offset)-",forHTTPHeaderField:"Range")}
        completionHandler(next)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping(URLSession.ResponseDisposition)->Void) {
        do {
            guard let http=response as? HTTPURLResponse else {throw ModelFailure.format}
            guard http.statusCode == 200 || http.statusCode == 206 else {throw ModelFailure.http(http.statusCode)}
            guard http.value(forHTTPHeaderField:"Content-Encoding").map({$0.lowercased() == "identity"}) ?? true else {throw ModelFailure.format}
            let start: UInt64
            if http.statusCode == 206 {
                let value=http.value(forHTTPHeaderField:"Content-Range") ?? ""
                let expected="bytes \(offset)-"
                guard value.hasPrefix(expected),let slash=value.firstIndex(of:"/"),UInt64(value[value.index(after:slash)...]) == entry.bytes,
                      let dash=value.firstIndex(of:"-"),let end=UInt64(value[value.index(after:dash)..<slash]),end >= offset,end < entry.bytes else {throw ModelFailure.range}
                start=offset
            } else {start=0}
            if response.expectedContentLength >= 0,UInt64(response.expectedContentLength) != entry.bytes-start {throw ModelFailure.size}
            if !FileManager.default.fileExists(atPath:part.path) {guard FileManager.default.createFile(atPath:part.path,contents:nil) else {throw ModelFailure.storage}}
            let handle=try FileHandle(forWritingTo:part);file=handle
            if start == 0 {try handle.truncate(atOffset:0)}
            guard try handle.seekToEnd() == start else {throw ModelFailure.range}
            received=start;progress(received);completionHandler(.allow)
        } catch {failure=error;completionHandler(.cancel)}
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else {return}
        do {
            guard UInt64(data.count) <= entry.bytes-received else {throw ModelFailure.size}
            guard let file else {throw ModelFailure.storage}
            try file.write(contentsOf:data);received += UInt64(data.count)
            let now=ProcessInfo.processInfo.systemUptime
            if received == entry.bytes || now-lastProgress >= 0.1 {lastProgress=now;progress(received)}
        } catch {failure=error;dataTask.cancel()}
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {try file?.synchronize();try file?.close()} catch {if failure == nil {failure=error}}
        file=nil
        if let failure {continuation?.resume(throwing:failure)}
        else if let error {continuation?.resume(throwing:error)}
        else if received != entry.bytes {continuation?.resume(throwing:ModelFailure.size)}
        else {continuation?.resume()}
        continuation=nil;self.task=nil;self.session=nil;session.finishTasksAndInvalidate()
    }
}

actor IrodoriModelInstaller {
    static let shared=IrodoriModelInstaller()
    private struct Receipt: Codable {let sha256:String;let filename:String}
    let root: URL
    private let context: IrodoriModelCatalog.Context
    private let approved: [IrodoriModelCatalog.Entry]
    private let configuration: URLSessionConfiguration
    private let fileValidator: @Sendable(URL)throws->Void
    private var busy=false
    private let signingKey: Data
    private var checkedSignedCatalog = false
    private var activeSignedCatalog: (catalog: IrodoriSignedModelAdditions, envelope: Data)?
    private var lastSignedFetch: Date?
    init(root: URL = IrodoriConfiguration.directory, context: IrodoriModelCatalog.Context = .current, approved: [IrodoriModelCatalog.Entry] = IrodoriModelCatalog.embedded.models, configuration: URLSessionConfiguration = .ephemeral,
         fileValidator: @escaping @Sendable(URL)throws->Void = IrodoriModelInstaller.validateNativeFile,
         signingKey: Data = IrodoriSignedModelAdditions.publicKey) {
        self.root=root;self.context=context;self.approved=approved;self.configuration=configuration;self.fileValidator=fileValidator;self.signingKey=signingKey
        configuration.httpCookieStorage=nil;configuration.urlCredentialStorage=nil;configuration.urlCache=nil;configuration.httpShouldSetCookies=false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData;configuration.timeoutIntervalForRequest=60;configuration.timeoutIntervalForResource=3600
    }
    static func validateNativeFile(_ url: URL) throws {
        let info=try IrodoriGGUF.read(url)
        guard info.strings["general.architecture"] == "irodori-tts",
              let layout = info.integers["speech.layout"],
              IrodoriModelCatalog.supportedMainModelLayouts.contains(layout) else { throw ModelFailure.format }
        try IrodoriVoiceCapabilities.validateMainModel(url)
    }
    private var signedIndexURL: URL { root.appendingPathComponent("Catalog/signed-additions-v1.json") }
    private func signedProofURL(_ hash: String) -> URL { root.appendingPathComponent("ModelApprovals/" + hash + ".json") }
    private func decodeSigned(_ bytes: Data) throws -> IrodoriSignedModelAdditions {
        try IrodoriSignedModelAdditions.verified(bytes, key: signingKey, context: context, builtIn: approved)
    }
    private func activeSigned() -> (catalog: IrodoriSignedModelAdditions, envelope: Data)? {
        if !checkedSignedCatalog {
            checkedSignedCatalog = true
            if let bytes = IrodoriSignedModelAdditions.readEnvelope(signedIndexURL), let catalog = try? decodeSigned(bytes) {
                activeSignedCatalog = (catalog, bytes)
            }
        }
        return activeSignedCatalog
    }
    private func archivedSignedEntry(_ hash: String) -> (IrodoriModelCatalog.Entry, Data)? {
        guard IrodoriVoiceCompatibility.validHash(hash),
              let bytes = IrodoriSignedModelAdditions.readEnvelope(signedProofURL(hash)),
              let catalog = try? decodeSigned(bytes),
              let entry = catalog.models.first(where: { $0.sha256 == hash }), installed(entry) != nil else { return nil }
        return (entry, bytes)
    }
    private func archivedSignedEntries() -> [IrodoriModelCatalog.Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: receipts.path)) ?? []
        return files.sorted().compactMap { name in
            guard name.hasSuffix(".json") else { return nil }
            return archivedSignedEntry(String(name.dropLast(5)))?.0
        }
    }
    func signedEntries() -> (available: [IrodoriModelCatalog.Entry], installed: [IrodoriModelCatalog.Entry]) {
        (activeSigned()?.catalog.models ?? [], archivedSignedEntries())
    }
    private func signedProof(for entry: IrodoriModelCatalog.Entry) -> Data? {
        if let active = activeSigned(), active.catalog.models.contains(entry) { return active.envelope }
        if let (archived, bytes) = archivedSignedEntry(entry.sha256), archived == entry { return bytes }
        return nil
    }
    func signedPlaybackEntry(forHash hash: String, selectedPath: String) -> IrodoriModelCatalog.Entry? {
        let entry = activeSigned()?.catalog.models.first(where: { $0.sha256 == hash }) ?? archivedSignedEntry(hash)?.0
        guard let entry, context.canSelectForPlayback(entry), let url = installed(entry),
              (try? relativePath(for: url)) == selectedPath else { return nil }
        return entry
    }
    func selectedPDDEntry(path: String) -> IrodoriModelCatalog.Entry? {
        let local = approved.filter { $0.pddSteps != nil }
        let selectedHash = URL(fileURLWithPath: path).lastPathComponent.prefix(64)
        if let signed = signedPlaybackEntry(forHash: String(selectedHash), selectedPath: path), signed.pddSteps != nil {
            return signed
        }
        return local.first { entry in
            guard let file = installed(entry) else { return false }
            return (try? relativePath(for: file)) == path
        }
    }

    @discardableResult func acceptSignedAdditions(_ bytes: Data?) -> Bool {
        guard !busy, let bytes, let candidate = try? decodeSigned(bytes) else { return false }
        let active = activeSigned()
        if let active, candidate.sequence <= active.catalog.sequence { return active.catalog == candidate }
        let known = (active?.catalog.models ?? []) + archivedSignedEntries()
        guard !candidate.models.contains(where: { fresh in
            known.contains { previous in
                (previous.id == fresh.id || previous.sha256 == fresh.sha256) && previous != fresh
            }
        }) else { return false }
        do {
            try prepareRoot()
            try FileManager.default.createDirectory(at: signedIndexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: signedIndexURL, options: .atomic)
            activeSignedCatalog = (candidate, bytes)
            return true
        } catch { return false }
    }
    func refreshSignedAdditions(force: Bool) async -> Bool {
        guard context.iosMajor >= 18, !busy else { return false }
        if !force, let lastSignedFetch, Date().timeIntervalSince(lastSignedFetch) < 900 { return false }
        lastSignedFetch = Date()
        return acceptSignedAdditions(await IrodoriSignedModelAdditions.fetch())
    }

    /// A signed declaration is not enough. Verify the installed artifact has the
    /// sampler, weight type, and voice/codec capabilities this binary can use.
    static func validateSignedFile(_ url: URL, entry: IrodoriModelCatalog.Entry) throws {
        let metadata = try IrodoriGGUF.read(url)
        let pdd = entry.pddSteps
        guard metadata.integers["speech.layout"] == entry.expectedLayout,
              metadata.strings["irodori-tts.flow"] == (pdd == nil ? "rf_velocity" : "pdd"),
              metadata.strings["irodori-tts.codec.sha256"] == "67cb1a241c3b75d7c5f46c966fca711e7962422da98f7f32ee2863d39dbe794d",
              pdd == nil || metadata.integers["irodori-tts.sampler.default_steps"] == pdd.map(UInt64.init)
        else { throw ModelFailure.format }
        var info: OpaquePointer?
        guard speech_model_info_open(url.path, &info) == SPEECH_OK, let info else { throw ModelFailure.format }
        defer { speech_model_info_free(info) }
        guard speech_model_info_sample_rate(info) == 48000,
              String(cString: speech_model_info_weight_type(info)) == (pdd == nil ? "Q4_K" : "Q8_0"),
              speech_model_info_takes(info, SPEECH_OPT_VOICE_CAPTION) != 0,
              (0..<speech_model_info_voice_count(info)).contains(where: {
                  String(cString: speech_model_info_voice_name(info, $0)) == "none"
              }) else { throw ModelFailure.format }
        if pdd != nil {
            guard (0..<speech_model_info_option_choice_count(info, SPEECH_OPT_CODEC_DECODER)).contains(where: {
                String(cString: speech_model_info_option_choice(info, SPEECH_OPT_CODEC_DECODER, $0)) == IrodoriRuntime.pddDecoder
            }) else { throw ModelFailure.format }
        }
    }

    private func validate(_ entry: IrodoriModelCatalog.Entry) throws {
        let catalog=IrodoriModelCatalog(version:IrodoriModelCatalog.catalogVersion,requirements:IrodoriModelCatalog.embedded.requirements,models:[entry])
        if signedProof(for: entry) == nil { try catalog.validate(context:context,approved:approved) }
        guard context.canUse(entry) else { throw ModelFailure.format }
    }
    private func prepareRoot() throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        var directory=root;var values=URLResourceValues();values.isExcludedFromBackup=true
        try directory.setResourceValues(values)
    }
    private var receipts: URL {root.appendingPathComponent("ModelReceipts",isDirectory:true)}
    private func receiptURL(_ entry: IrodoriModelCatalog.Entry)->URL {receipts.appendingPathComponent(entry.sha256+".json")}
    func installed(_ entry: IrodoriModelCatalog.Entry)->URL? {
        guard let data=try? Data(contentsOf:receiptURL(entry)),data.count <= 4096,let receipt=try? JSONDecoder().decode(Receipt.self,from:data),receipt.sha256 == entry.sha256,
              receipt.filename.hasPrefix("DownloadedModels/"),!receipt.filename.contains("..") else {return nil}
        let url=root.appendingPathComponent(receipt.filename).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.resolvingSymlinksInPath().path+"/DownloadedModels/"),let size=try? FileManager.default.attributesOfItem(atPath:url.path)[.size] as? NSNumber,size.uint64Value == entry.bytes else {return nil}
        return url
    }
    private func consentURL(_ entry: IrodoriModelCatalog.Entry)->URL {root.appendingPathComponent("ModelConsents").appendingPathComponent(entry.consentKey+".txt")}
    func hasConsent(_ entry: IrodoriModelCatalog.Entry)->Bool {(try? String(contentsOf:consentURL(entry),encoding:.utf8)) == entry.consentKey}
    func agree(_ entry: IrodoriModelCatalog.Entry, key: String) throws {
        try validate(entry);guard key == entry.consentKey else {throw ModelFailure.consent};try prepareRoot()
        let url=consentURL(entry);try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(key.utf8).write(to:url,options:.atomic)
    }
    func relativePath(for url: URL) throws -> String {
        let prefix=root.resolvingSymlinksInPath().path+"/";let path=url.resolvingSymlinksInPath().path
        guard path.hasPrefix(prefix) else {throw ModelFailure.storage};return String(path.dropFirst(prefix.count))
    }
    /// Selection is a separate user action; this function never changes current configuration.
    func verifyInstalled(_ entry: IrodoriModelCatalog.Entry) throws -> URL {
        try validate(entry);guard hasConsent(entry) else {throw ModelFailure.consent}
        guard let url=installed(entry),try IrodoriVoiceAssetStore.streamHash(url,maximum:entry.bytes) == entry.sha256 else {throw ModelFailure.hash}
        try fileValidator(url)
        if entry.id.hasPrefix("signed-") { try Self.validateSignedFile(url, entry: entry) }
        return url
    }
    /// Receipt-backed display only: no whole-model hashing on a settings redraw.
    func displayName(for model: String) -> String {
        guard !model.isEmpty else { return NSLocalizedString("IrodoriSettings_NoModel", comment: "") }
        for entry in approved + (activeSigned()?.catalog.models ?? []) + archivedSignedEntries() {
            if let url = installed(entry), (try? relativePath(for: url)) == model { return entry.name }
        }
        let url = root.appendingPathComponent(model).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { return NSLocalizedString("IrodoriUI_ModelInfoUnavailable", comment: "") }
        var info: OpaquePointer?
        if speech_model_info_open(url.path, &info) == SPEECH_OK, let info {
            defer { speech_model_info_free(info) }
            let name = String(cString: speech_model_info_name(info))
            let weight = String(cString: speech_model_info_weight_type(info))
            if !name.isEmpty { return String((name + (weight.isEmpty ? "" : " " + weight)).prefix(200)) }
        }
        let leaf = url.deletingPathExtension().lastPathComponent
        if UUID(uuidString: leaf) != nil || model.hasPrefix("DownloadedModels/") { return NSLocalizedString("IrodoriUI_ImportedUnknown", comment: "") }
        return String(leaf.prefix(160))
    }
    func adopt(_ entry: IrodoriModelCatalog.Entry) throws {
        guard !busy else { throw ModelFailure.busy }
        guard context.canSelectForPlayback(entry) else { throw ModelFailure.format }
        let url = try verifyInstalled(entry)
        try Task.checkCancellation()
        var config = IrodoriConfiguration.current
        config.model = try relativePath(for: url); config.save()
    }
    private func deletionPath(directory: String, leaf: String) throws -> URL {
        let base = root.resolvingSymlinksInPath().appendingPathComponent(directory)
        guard base.resolvingSymlinksInPath().path == base.path else { throw ModelFailure.storage }
        let result = base.appendingPathComponent(leaf)
        if FileManager.default.fileExists(atPath: result.path) {
            guard try FileManager.default.attributesOfItem(atPath: result.path)[.type] as? FileAttributeType == .typeRegular,
                  result.resolvingSymlinksInPath().path == result.path else { throw ModelFailure.storage }
        }
        return result
    }
    /// Deletes this receipt's one downloaded model and its resumable partial; retains consent.
    func removeDownloaded(_ entry: IrodoriModelCatalog.Entry) async throws {
        try validate(entry)
        guard !busy else { throw ModelFailure.busy }
        busy = true; defer { busy = false }
        let receiptFile = try deletionPath(directory: "ModelReceipts", leaf: entry.sha256 + ".json")
        guard let receiptSize = try FileManager.default.attributesOfItem(atPath: receiptFile.path)[.size] as? NSNumber, receiptSize.uint64Value <= 4096 else { throw ModelFailure.storage }
        let data = try Data(contentsOf: receiptFile)
        guard data.count <= 4096, let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.sha256 == entry.sha256 else { throw ModelFailure.storage }
        let leaf = URL(fileURLWithPath: receipt.filename).lastPathComponent
        let prefix = entry.sha256 + "-"
        guard receipt.filename == "DownloadedModels/" + leaf, leaf.hasPrefix(prefix), leaf.hasSuffix(".gguf"),
              UUID(uuidString: String(leaf.dropFirst(prefix.count).dropLast(5))) != nil else { throw ModelFailure.storage }
        let model = try deletionPath(directory: "DownloadedModels", leaf: leaf)
        let partial = try deletionPath(directory: "ModelDownloads", leaf: entry.sha256 + ".part")
        guard IrodoriConfiguration.current.model != receipt.filename else { throw ModelFailure.busy }
        try await IrodoriRuntime.shared.removeModelFileIfUnused(model, sha256: entry.sha256) {
            guard IrodoriConfiguration.current.model != receipt.filename else { throw ModelFailure.busy }
            try FileManager.default.removeItem(at: model)
            IrodoriVoiceIdentity.invalidatePlanningSignatures()
            try FileManager.default.removeItem(at: receiptFile)
            if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
        }
    }
    func download(_ entry: IrodoriModelCatalog.Entry, selectIfUnconfigured: Bool = false, progress: @escaping @Sendable(UInt64)->Void = {_ in}) async throws -> URL {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        try validate(entry);guard hasConsent(entry) else {throw ModelFailure.consent};guard !busy else {throw ModelFailure.busy};busy=true;defer {busy=false}
        let proof = signedProof(for: entry)
        let maySelectFirst = selectIfUnconfigured && context.canSelectForPlayback(entry) && IrodoriConfiguration.current.model.isEmpty
        if installed(entry) != nil,let existing=try? verifyInstalled(entry) {
            try Task.checkCancellation()
            if maySelectFirst { _ = IrodoriConfiguration.selectFirstDownloadedModelIfUnselected(try relativePath(for: existing)) }
            return existing
        }
        try prepareRoot()
        let fm=FileManager.default
        let staging=root.appendingPathComponent("ModelDownloads",isDirectory:true);try fm.createDirectory(at:staging,withIntermediateDirectories:true)
        let part=staging.appendingPathComponent(entry.sha256+".part")
        if fm.fileExists(atPath:part.path),try fm.attributesOfItem(atPath:part.path)[.type] as? FileAttributeType != .typeRegular {throw ModelFailure.storage}
        var offset=(try? fm.attributesOfItem(atPath:part.path)[.size] as? NSNumber)?.uint64Value ?? 0
        if offset > entry.bytes {try fm.removeItem(at:part);offset=0}
        do {
            if offset < entry.bytes {
                let transfer=IrodoriModelTransfer(entry:entry,part:part,offset:offset,configuration:configuration,progress:progress)
                do {try await transfer.run()}
                catch {
                    if case ModelFailure.http(416) = error,offset > 0 {
                        try fm.removeItem(at:part)
                        let restart=IrodoriModelTransfer(entry:entry,part:part,offset:0,configuration:configuration,progress:progress)
                        try await restart.run()
                    } else {throw error}
                }
            }
            try Task.checkCancellation()
            guard let size=try fm.attributesOfItem(atPath:part.path)[.size] as? NSNumber,size.uint64Value == entry.bytes else {throw ModelFailure.size}
            guard try IrodoriVoiceAssetStore.streamHash(part,maximum:entry.bytes) == entry.sha256 else {throw ModelFailure.hash}
            // The native metadata validator expects a GGUF suffix, but the verified bytes stay private.
            let checked=staging.appendingPathComponent(UUID().uuidString+".gguf")
            try fm.moveItem(at:part,to:checked)
            var published=false
            defer {
                if !published {
                    if (Task.isCancelled || StorefrontFeaturePolicy.isRestricted),!fm.fileExists(atPath:part.path) {try? fm.moveItem(at:checked,to:part)}
                    else {try? fm.removeItem(at:checked)}
                }
            }
            guard let expectedLayout = entry.expectedLayout,
                  try IrodoriGGUF.read(checked).integers["speech.layout"] == expectedLayout else { throw ModelFailure.format }
            try fileValidator(checked)
            if proof != nil { try Self.validateSignedFile(checked, entry: entry) }
            try Task.checkCancellation();try StorefrontFeaturePolicy.requireOptionalFeatures()
            let folder=root.appendingPathComponent("DownloadedModels",isDirectory:true);try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            let target=folder.appendingPathComponent(entry.sha256+"-"+UUID().uuidString+".gguf")
            try fm.moveItem(at:checked,to:target)
            do {
                try fm.createDirectory(at:receipts,withIntermediateDirectories:true)
                if let proof {
                    let approval = signedProofURL(entry.sha256)
                    try fm.createDirectory(at: approval.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try proof.write(to: approval, options: .atomic)
                }
                let receipt=Receipt(sha256:entry.sha256,filename:try relativePath(for:target))
                try JSONEncoder().encode(receipt).write(to:receiptURL(entry),options:.atomic)
            } catch {try? fm.removeItem(at:target);throw error}
            published=true
            try Task.checkCancellation()
            if maySelectFirst { _ = IrodoriConfiguration.selectFirstDownloadedModelIfUnselected(try relativePath(for: target)) }
            return target
        } catch {
            if case ModelFailure.hash = error {try? fm.removeItem(at:part)}
            if case ModelFailure.size = error {try? fm.removeItem(at:part)}
            throw error
        }
    }
}

@available(iOS 16, *)
@MainActor final class IrodoriModelCatalogViewModel: ObservableObject {
    @Published var entries:[IrodoriModelCatalog.Entry]=[]
    @Published var downloaded:Set<String>=[]
    var downloadedEntries: [IrodoriModelCatalog.Entry] { entries.filter { downloaded.contains($0.id) } }
    private var signedOfferIDs = Set<String>()
    var availableEntries: [IrodoriModelCatalog.Entry] {
        entries.filter { context.canOfferNewDownload($0) && !downloaded.contains($0.id) && (!$0.id.hasPrefix("signed-") || signedOfferIDs.contains($0.id)) }
    }
    @Published var busy=false
    @Published var selectedID: String?
    @Published var downloadingID: String?
    @Published var canPause=false
    @Published var status=""
    @Published var failure:String?
    @Published var received:UInt64=0
    @Published var expected:UInt64=0
    private let store: IrodoriModelCatalogStore
    private let installer: IrodoriModelInstaller
    private let context: IrodoriModelCatalog.Context
    private let approved: [IrodoriModelCatalog.Entry]
    init(store: IrodoriModelCatalogStore? = nil, installer: IrodoriModelInstaller = .shared,
         context: IrodoriModelCatalog.Context = .current, approved: [IrodoriModelCatalog.Entry] = IrodoriModelCatalog.embedded.models) {
        self.store = store ?? IrodoriModelCatalogStore(root: IrodoriConfiguration.directory.appendingPathComponent("Catalog"), context: context)
        self.installer = installer; self.context = context; self.approved = approved
    }
    private var work:Task<Void,Never>?
    private var operationID=UUID()
    func load() {
        Task {
            await loadCurrentCatalog()
            #if DEBUG
            if IrodoriConfiguration.isRegistrationUITesting { return }
            #endif
            if await installer.refreshSignedAdditions(force: false), !busy { await loadCurrentCatalog() }
        }
    }
    private func loadCurrentCatalog() async {
        let value = await store.catalog()
        do {
            try value.validate(context: context, approved: approved)
            let signed = await installer.signedEntries()
            signedOfferIDs = Set(signed.available.map(\.id))
            let listed = Set(value.models.map(\.id))
            var all = value.models + approved.filter { !$0.isListedForNewDownload && !listed.contains($0.id) }
            all += signed.available + signed.installed.filter { !signedOfferIDs.contains($0.id) }
            entries = all.filter { context.canUse($0) }
            await updateInstalled()
        } catch { status = ""; failure = error.localizedDescription; entries = [] }
    }
    private func updateInstalled() async {
        #if DEBUG
        let started = ProcessInfo.processInfo.systemUptime
        #endif
        var ids = Set<String>()
        var installedPaths: [String: String] = [:]
        for entry in entries {
            if let url = await installer.installed(entry) {
                ids.insert(entry.id)
                if let path = try? await installer.relativePath(for: url) { installedPaths[path] = entry.id }
            }
        }
        downloaded = ids; selectedID = installedPaths[IrodoriConfiguration.current.model]
        #if DEBUG
        print("[IrodoriCatalog] installed_check count=\(entries.count) seconds=\(ProcessInfo.processInfo.systemUptime - started)")
        #endif
    }
    func refresh() {
        guard !busy else {return};busy=true;canPause=false;status=NSLocalizedString("IrodoriUI_CheckingCatalog", comment: "")
        work=Task {
            defer {busy=false;work=nil}
            let config=await NovelSpeakerUtility.GetNovelSpeakerRemoteConfigAsync()
            guard !Task.isCancelled else {return}
            let accepted=await store.accept(config.irodoriModelCatalogData)
            let acceptedSigned = await installer.refreshSignedAdditions(force: true)
            await loadCurrentCatalog()
            status=(accepted || acceptedSigned) ? NSLocalizedString("IrodoriUI_CatalogUpdated", comment: "") : NSLocalizedString("IrodoriUI_UsingKnownCatalog", comment: "")
        }
    }
    func download(_ entry:IrodoriModelCatalog.Entry,agree:Bool) {
        guard !busy, context.canOfferNewDownload(entry) else {return};busy=true;canPause=true;downloadingID=entry.id;received=0;expected=entry.bytes;status=NSLocalizedString("IrodoriUI_Downloading", comment: "")
        let operation=UUID();operationID=operation
        work=Task {
            defer {busy=false;work=nil;downloadingID=nil}
            do {
                if agree {try await installer.agree(entry,key:entry.consentKey)}
                _ = try await installer.download(entry, selectIfUnconfigured: true) { [weak self] bytes in Task { @MainActor in if let self,self.busy,self.canPause,self.operationID == operation {self.received=bytes} } }
                await updateInstalled();status=NSLocalizedString(selectedID == entry.id ? "IrodoriUI_DownloadInUse" : "IrodoriUI_DownloadSaved", comment: "")
            } catch {if Task.isCancelled || error is CancellationError {status=NSLocalizedString("IrodoriUI_DownloadPaused", comment: "")} else {status="";failure=error.localizedDescription}}
        }
    }
    func isVoiceDesignOnly(_ entry: IrodoriModelCatalog.Entry) -> Bool { context.isVoiceDesignOnly(entry) }
    func use(_ entry:IrodoriModelCatalog.Entry) {
        guard !busy, selectedID != entry.id, context.canSelectForPlayback(entry) else {return};busy=true;canPause=false
        work=Task {
            defer {busy=false;work=nil}
            do {try await installer.adopt(entry);await updateInstalled();status=NSLocalizedString("IrodoriUI_Selected", comment: "")}
            catch {status="";failure=error.localizedDescription}
        }
    }
    func remove(_ entry: IrodoriModelCatalog.Entry) {
        guard !busy else { return }; busy = true; canPause = false
        work = Task {
            defer { busy = false; work = nil }
            do { try await installer.removeDownloaded(entry); await updateInstalled(); status = NSLocalizedString("IrodoriUI_Deleted", comment: "") }
            catch { await updateInstalled(); status = ""; failure = NSLocalizedString("IrodoriUI_DeleteFailed", comment: "") + error.localizedDescription }
        }
    }
    func pause() {work?.cancel()}
}

@available(iOS 16, *)
struct IrodoriModelCatalogView: View {
    @StateObject private var model: IrodoriModelCatalogViewModel
    @MainActor init() {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-IrodoriPolicyModelFlowTesting") {
            _model = StateObject(wrappedValue: IrodoriVoiceRegistrationUITestFixture.policyCatalogModel())
        } else { _model = StateObject(wrappedValue: IrodoriModelCatalogViewModel()) }
        #else
        _model = StateObject(wrappedValue: IrodoriModelCatalogViewModel())
        #endif
    }
    @State private var terms: IrodoriModelCatalog.Entry?
    @State private var details: IrodoriModelCatalog.Entry?
    private func state(_ entry: IrodoriModelCatalog.Entry) -> (String, String) {
        if model.downloadingID == entry.id { return ("IrodoriUI_Downloading", "arrow.down.circle") }
        if model.selectedID == entry.id { return ("IrodoriUI_InUse", "checkmark.circle.fill") }
        if model.downloaded.contains(entry.id) { return ("IrodoriUI_Downloaded", "checkmark.circle") }
        return ("IrodoriUI_Download", "arrow.down.circle")
    }
    private func row(_ entry: IrodoriModelCatalog.Entry) -> some View {
        let status = state(entry)
        return HStack(alignment: .center, spacing: 12) {
            Button {
                if model.downloaded.contains(entry.id) {
                    if model.isVoiceDesignOnly(entry) { details = entry } else { model.use(entry) }
                } else { terms = entry }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.name).font(.body).multilineTextAlignment(.leading)
                    IrodoriModelPurposeNote(entry: entry, voiceDesignOnly: model.isVoiceDesignOnly(entry))
                    HStack(alignment: .top) {
                        Text(String(format: "%.1f MB", Double(entry.bytes) / 1000000))
                        Spacer(minLength: 8)
                        Label(NSLocalizedString(status.0, comment: ""), systemImage: status.1)
                    }.font(.subheadline)
                    if model.downloadingID == entry.id {
                        ProgressView(value: Double(model.received), total: Double(max(model.expected, 1)))
                    }
                }.foregroundColor(.accentColor).frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).disabled(model.busy).accessibilityIdentifier("IrodoriModelChoose-" + entry.id)
            Button { details = entry } label: { Image(systemName: "info.circle").frame(minWidth: 44, minHeight: 44) }
                .buttonStyle(.borderless).accessibilityLabel(Text("IrodoriUI_ModelDetails"))
                .accessibilityIdentifier("IrodoriModelInfo-" + entry.id)
        }
    }
    var body: some View {
        Form {
            Section {
                Text("IrodoriUI_ModelListHelp")
                Text("IrodoriUI_ModelVerificationHelp")
                if model.entries.contains(where: { $0.isListedForNewDownload }) {
                    Text("IrodoriV5SharedPronunciationNote").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("IrodoriUI_Downloaded") {
                let entries = model.downloadedEntries
                if entries.isEmpty { Text("IrodoriUI_NoDownloadedModels") }
                ForEach(entries) { row($0) }
            }
            Section("IrodoriUI_AvailableModels") {
                ForEach(model.availableEntries) { row($0) }
            }
            Section {
                Button("IrodoriUI_RefreshCatalog") { model.refresh() }.disabled(model.busy)
                Text("IrodoriUI_CatalogCacheHelp")
                if model.busy {
                    if model.canPause { Button("IrodoriUI_PauseDownload") { model.pause() } }
                    else { ProgressView("IrodoriUI_Checking") }
                }
                if !model.status.isEmpty { Text(model.status).accessibilityIdentifier("IrodoriModelStatus") }
            }
            if !IrodoriRuntime.isCPUOnlyPlaybackDevice {
                Section { IrodoriManualModelImportButton(onImported: { model.load() }).disabled(model.busy) }
            }
        }.navigationTitle("IrodoriUI_GetModels").onAppear { model.load() }
        .operationErrorAlert($model.failure)
        .onDisappear { if details == nil && terms == nil { model.pause() } }
        .onReceive(NotificationCenter.default.publisher(for: StorefrontFeaturePolicy.changed)) { _ in
            if StorefrontFeaturePolicy.isRestricted { model.pause() }
        }
        .sheet(item: $terms) { entry in
            IrodoriModelTermsView(entry: entry) { model.download(entry, agree: true) }
        }
        .sheet(item: $details) { entry in IrodoriModelDetailsView(entry: entry, model: model) }
    }
}

@available(iOS 16, *)
private struct IrodoriModelTermsView: View {
    let entry: IrodoriModelCatalog.Entry
    let onAgree: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(entry.name).font(.headline)
                    Text(entry.displayedLicenseTitle).font(.headline)
                    Text(entry.license.text)
                    Link("IrodoriUI_PinnedLicense", destination: URL(string: entry.license.url)!)
                    Button("IrodoriUI_AgreeDownload") { dismiss(); onAgree() }.accessibilityIdentifier("IrodoriModelAgreeDownload")
                    Button("IrodoriUI_Cancel") { dismiss() }
                }.padding()
            }.navigationTitle("IrodoriUI_ModelTerms")
        }
    }
}

@available(iOS 16, *)
private struct IrodoriModelPurposeNote: View {
    let entry: IrodoriModelCatalog.Entry
    let voiceDesignOnly: Bool

    var body: some View {
        if voiceDesignOnly {
            Text("IrodoriSE2VoiceDesignOnly")
                .font(.footnote)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        } else if let steps = entry.pddSteps {
            Text(LocalizedStringKey(steps == 4 ? "IrodoriPDD4Purpose" : "IrodoriPDD2Purpose"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if entry.expectedLayout == 4 {
            Text("IrodoriV5StandardModelPurpose")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if entry.expectedLayout == 5 {
            Text("IrodoriV5MFModelPurpose")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@available(iOS 16, *)
private struct IrodoriModelDetailsView: View {
    let entry: IrodoriModelCatalog.Entry
    @ObservedObject var model: IrodoriModelCatalogViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var showingTerms = false
    @State private var deleting = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(entry.name).font(.headline)
                    IrodoriModelPurposeNote(entry: entry, voiceDesignOnly: model.isVoiceDesignOnly(entry))
                    if entry.isListedForNewDownload {
                        Text("IrodoriV5SharedPronunciationNote").font(.footnote).foregroundStyle(.secondary)
                    }
                    Text(String(format: "%.1f MB", Double(entry.bytes) / 1000000))
                    if model.selectedID == entry.id { Label("IrodoriUI_InUse", systemImage: "checkmark.circle.fill") }
                    else if model.downloaded.contains(entry.id) { Text("IrodoriUI_Downloaded") }
                    if IrodoriRuntime.isCPUOnlyPlaybackDevice {
                        Text(String(format: NSLocalizedString("IrodoriSE2ModelRequirements", comment: ""), max(18, entry.minimumIOS)))
                    } else {
                        Text(String(format: NSLocalizedString("IrodoriUI_ModelRequirements", comment: ""), entry.minimumIOS))
                    }
                    Text(String(format: NSLocalizedString("IrodoriUI_ModelSource", comment: ""), URL(string: entry.url)?.host ?? ""))
                    Text(entry.displayedLicenseTitle)
                    Link("IrodoriUI_PinnedLicense", destination: URL(string: entry.license.url)!)
                }
                if entry.isListedForNewDownload {
                    Section {
                        Button(LocalizedStringKey(model.downloaded.contains(entry.id) ? "IrodoriUI_RedownloadTerms" : "IrodoriUI_DownloadTerms")) { showingTerms = true }.disabled(model.busy)
                    }
                } else {
                    Section { Text("IrodoriUI_LegacyModelNotOffered") }
                }
                if model.downloaded.contains(entry.id) {
                    Section {
                        Button("IrodoriUI_DeleteDownloaded", role: .destructive) { deleting = true }.disabled(model.busy)
                            .accessibilityIdentifier("IrodoriModelDelete-" + entry.id)
                        Text("IrodoriUI_DeleteScope")
                    }
                }
            }.navigationTitle("IrodoriUI_ModelDetails")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("IrodoriUI_Done") { dismiss() } } }
            .sheet(isPresented: $showingTerms) {
                IrodoriModelTermsView(entry: entry) { model.download(entry, agree: true); dismiss() }
            }
            .alert("IrodoriUI_DeleteDownloaded", isPresented: $deleting) {
                Button("IrodoriUI_Delete", role: .destructive) { model.remove(entry); dismiss() }
                Button("IrodoriUI_Cancel", role: .cancel) {}
            } message: {
                let description = String(format: NSLocalizedString("IrodoriUI_DeleteConfirmation", comment: ""), entry.name, String(format: "%.1f MB", Double(entry.bytes) / 1000000))
                Text(entry.isListedForNewDownload ? description : description + "\n\n" + NSLocalizedString("IrodoriUI_LegacyModelNotOffered", comment: ""))
            }
        }
    }
}

#endif
