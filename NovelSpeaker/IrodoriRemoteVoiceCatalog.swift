#if !os(watchOS) && !targetEnvironment(macCatalyst)
import Foundation
import SwiftUI
import AVFoundation
import CryptoKit
import RealmSwift

struct IrodoriRemoteCatalogConfiguration: Sendable {
    let url: URL
    let development: Bool
    init(url: URL, development: Bool = false) throws {
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.lastPathComponent == "catalog.json", let host = url.host else { throw IrodoriCatalogError.invalid }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        let local = host == "localhost" || (parts.count == 4 && parts.allSatisfy { (0...255).contains($0) } &&
            (parts[0] == 127 || parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))))
        #if DEBUG
        if development { guard local, ["http", "https"].contains(url.scheme ?? "") else { throw IrodoriCatalogError.invalid } }
        else { guard url.scheme == "https", !local else { throw IrodoriCatalogError.invalid } }
        #else
        guard !development, url.scheme == "https", !local else { throw IrodoriCatalogError.invalid }
        #endif
        self.url = url; self.development = development
    }
    static var current: Self? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-IrodoriDevelopmentCatalogURL"), i + 1 < args.count,
           let url = URL(string: args[i + 1]) { return try? .init(url: url, development: true) }
        if let value = Bundle.main.object(forInfoDictionaryKey: "IrodoriDevelopmentCatalogURL") as? String,
           let url = URL(string: value) { return try? .init(url: url, development: true) }
        #endif
        if let value = Bundle.main.object(forInfoDictionaryKey: "IrodoriVoiceCatalogURL") as? String,
           let url = URL(string: value) { return try? .init(url: url) }
        return nil
    }
    func resolve(_ path: String) throws -> URL {
        let basePath = url.deletingLastPathComponent().path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard !path.isEmpty, path.utf8.count <= 1024, !path.hasPrefix("/"),
              !path.contains(":"), !path.contains("?"), !path.contains("#"), !path.contains("\\"),
              let decoded = path.removingPercentEncoding,
              !decoded.contains("\\"), !decoded.contains("\0"),
              !decoded.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." || $0.isEmpty }),
              let url = URL(string: path, relativeTo: self.url)?.absoluteURL,
              sameOrigin(url), url.path.hasPrefix(prefix) else { throw IrodoriCatalogError.invalid }
        return url
    }
    func sameOrigin(_ other: URL) -> Bool { other.scheme == url.scheme && other.host == url.host && other.port == url.port && other.user == nil && other.password == nil }
}

enum IrodoriCatalogError: LocalizedError {
    case invalid, size, hash, http(Int), terms, unconfigured
    var errorDescription: String? {
        switch self {
        case .invalid: return NSLocalizedString("IrodoriCatalog_Invalid", comment: "")
        case .size: return NSLocalizedString("IrodoriCatalog_Size", comment: "")
        case .hash: return NSLocalizedString("IrodoriCatalog_Hash", comment: "")
        case .http(let n): return String(format: NSLocalizedString("IrodoriCatalog_HTTP", comment: ""), n)
        case .terms: return NSLocalizedString("IrodoriCatalog_TermsBlocked", comment: "")
        case .unconfigured: return NSLocalizedString("IrodoriCatalog_Unconfigured", comment: "")
        }
    }
}

struct IrodoriRemoteCatalogEntry: Identifiable, Sendable {
    let id: String, name: String, description: String
    let attributes: [String: String], provenance: String, terms: String, termsStatus: String, hasLicense: Bool
    let referenceWav: String, referenceBytes: Int, referenceSHA256: String
    let archive: String, archiveBytes: Int, archiveSHA256: String, internalVoiceID: String
    let voiceSHA256: String, compatibilityPath: String, rawJSON: String
    /// Matches the registered-voice list's Swift String comparison (not localizedStandardCompare).
    static func namePrecedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.name == rhs.name ? lhs.id < rhs.id : lhs.name < rhs.name
    }
    var provenanceDescription: String {
        let value=(try? JSONSerialization.jsonObject(with:Data(provenance.utf8))) as? [String:Any] ?? [:]
        let model=(value["model"] as? [String:Any])?["id"] as? String
        return [value["generator"] as? String, model, value["sourceCitation"] as? String].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"\n")
    }
    var termsDescription: String {
        if termsStatus == "pending" {return NSLocalizedString("IrodoriCatalog_PendingNotice",comment:"")}
        let value=(try? JSONSerialization.jsonObject(with:Data(terms.utf8))) as? [String:Any] ?? [:]
        return [value["license"] as? String, value["text"] as? String].compactMap{$0}.joined(separator:"\n")
    }
    var summary: String { description }
    static func parse(_ raw: [String: Any], configuration c: IrodoriRemoteCatalogConfiguration) throws -> Self {
        func text(_ d: [String: Any], _ k: String, max: Int = 4096) throws -> String {
            guard let s = d[k] as? String, s.utf8.count <= max else { throw IrodoriCatalogError.invalid }; return s
        }
        func positive(_ d: [String: Any], _ k: String, max: Int) throws -> Int {
            guard let n = d[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.rounded() == n.doubleValue,
                  n.doubleValue > 0, n.doubleValue <= Double(max) else { throw IrodoriCatalogError.invalid }; return n.intValue
        }
        func hash(_ d: [String: Any], _ k: String) throws -> String {
            let s = try text(d,k); guard IrodoriVoiceCompatibility.validHash(s) else { throw IrodoriCatalogError.invalid }; return s
        }
        func path(_ d: [String: Any], _ k: String) throws -> String { let p = try text(d,k); _ = try c.resolve(p); return p }
        guard let attrs = raw["attributes"] as? [String:String], attrs.count <= 16,
              attrs.allSatisfy({ $0.key.utf8.count <= 128 && $0.value.utf8.count <= 4096 }),
              let audio = raw["referenceAudio"] as? [String:Any],
              let engines = raw["engines"] as? [String:Any], let engine = engines["irodori-tts"] as? [String:Any],
              let archive = engine["archive"] as? [String:Any], let terms = raw["terms"] as? [String:Any],
              let prov = raw["provenance"] as? [String:Any] else { throw IrodoriCatalogError.invalid }
        let id = try text(raw,"id",max:128), name = try text(raw,"name",max:1024)
        guard !id.isEmpty, !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              try text(archive,"catalogID") == id else { throw IrodoriCatalogError.invalid }
        let internalID = try text(archive,"internalVoiceID")
        guard UUID(uuidString:internalID)?.uuidString.lowercased() == internalID else { throw IrodoriCatalogError.invalid }
        let image = raw["image"] as? String
        guard raw["image"] == nil || raw["image"] is NSNull || image != nil else { throw IrodoriCatalogError.invalid }
        if let image { _ = try c.resolve(image) }
        let json = try JSONSerialization.data(withJSONObject:raw, options:[.sortedKeys])
        guard json.count <= 32768 else { throw IrodoriCatalogError.size }
        let status = try text(terms,"status",max:128)
        guard status == (archive["rightsStatus"] as? String) else { throw IrodoriCatalogError.invalid }
        let description = raw["description"] as? String ?? ""
        guard description.utf8.count <= 4096 else { throw IrodoriCatalogError.invalid }
        return .init(id:id,name:name,description:description,attributes:attrs,
            provenance:String(data:try JSONSerialization.data(withJSONObject:prov,options:[.sortedKeys]),encoding:.utf8)!,
            terms:String(data:try JSONSerialization.data(withJSONObject:terms,options:[.sortedKeys]),encoding:.utf8)!,termsStatus:status,hasLicense:((terms["license"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty == false),
            referenceWav:try path(raw,"referenceWav"),referenceBytes:try positive(audio,"bytes",max:16*1024*1024),referenceSHA256:try hash(audio,"sha256"),
            archive:try path(archive,"url"),archiveBytes:try positive(archive,"bytes",max:32*1024*1024),archiveSHA256:try hash(archive,"sha256"),internalVoiceID:internalID,
            voiceSHA256:try hash(engine,"sha256"),compatibilityPath:try path(engine,"compatibility"),rawJSON:String(data:json,encoding:.utf8)!)
    }
    func information(configuration: IrodoriRemoteCatalogConfiguration) -> IrodoriCatalogProvenance {
        .init(version:1,catalogID:id,catalogURL:configuration.url.absoluteString,internalVoiceID:internalVoiceID,voiceSHA256:voiceSHA256,entryJSON:rawJSON)
    }
}

/// Prepared only from the loaded catalog; no per-voice request is needed for consent.
struct IrodoriCatalogBatchSummary: Identifiable {
    struct Condition: Identifiable {
        let id: Int
        let description: String
        var voices: [IrodoriRemoteCatalogEntry]
    }

    let id = UUID()
    let entries: [IrodoriRemoteCatalogEntry]
    let alreadyAddedCount: Int
    let archiveBytes: Int64
    let conditions: [Condition]

    init(entries: [IrodoriRemoteCatalogEntry], addedIDs: Set<String>) {
        self.entries = entries
        alreadyAddedCount = entries.reduce(into: 0) { if addedIDs.contains($1.id) { $0 += 1 } }
        archiveBytes = entries.reduce(into: Int64(0)) { $0 += Int64($1.archiveBytes) }
        var indexByTerms: [String: Int] = [:]
        var groups: [Condition] = []
        for entry in entries {
            // Use the complete terms object for identity, not just its title/license.
            if let index = indexByTerms[entry.terms] {
                groups[index].voices.append(entry)
            } else {
                let index = groups.count
                indexByTerms[entry.terms] = index
                groups.append(.init(id: index, description: entry.termsDescription, voices: [entry]))
            }
        }
        conditions = groups
    }
}

struct IrodoriRemoteCatalog: Sendable {
    static let maximumEntries = 1_000
    static let maximumManifestBytes = 4 * 1024 * 1024
    let entries: [IrodoriRemoteCatalogEntry]
    static func parse(_ data: Data, configuration: IrodoriRemoteCatalogConfiguration) throws -> Self {
        guard data.count <= maximumManifestBytes, let raw = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let version = raw["schemaVersion"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version.intValue == 1, version.doubleValue == 1,
              let list = raw["voices"] as? [[String:Any]], list.count <= maximumEntries else { throw IrodoriCatalogError.invalid }
        if !configuration.development { guard raw["publicationStatus"] as? String == "published", !(raw["license"] is NSNull), raw["license"] != nil else { throw IrodoriCatalogError.terms } }
        let entries = try list.map { try IrodoriRemoteCatalogEntry.parse($0, configuration:configuration) }
        guard Set(entries.map(\.id)).count == entries.count else { throw IrodoriCatalogError.invalid }
        return .init(entries:entries.sorted(by:IrodoriRemoteCatalogEntry.namePrecedes))
    }
}

private final class IrodoriCatalogRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let configuration: IrodoriRemoteCatalogConfiguration
    init(_ c: IrodoriRemoteCatalogConfiguration) { configuration = c }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(configuration.sameOrigin) == true ? request : nil)
    }
}
final class IrodoriCatalogClient: @unchecked Sendable {
    let configuration: IrodoriRemoteCatalogConfiguration
    private let session: URLSession
    init(_ c: IrodoriRemoteCatalogConfiguration, protocolClasses: [AnyClass]? = nil, requestTimeout: TimeInterval = 30, resourceTimeout: TimeInterval = 120) {
        configuration = c
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = requestTimeout; config.timeoutIntervalForResource = resourceTimeout
        config.protocolClasses = protocolClasses
        session = URLSession(configuration:config,delegate:IrodoriCatalogRedirectGuard(c),delegateQueue:nil)
    }
    deinit { session.invalidateAndCancel() }
    func data(_ path: String? = nil, maximum: Int, expectedBytes: Int? = nil, expectedHash: String? = nil,
              progress: @Sendable (Int,Int) -> Void = {_,_ in}) async throws -> Data {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let url = try path.map(configuration.resolve) ?? configuration.url
        var request = URLRequest(url:url); request.cachePolicy = .reloadIgnoringLocalCacheData
        let (stream,response) = try await session.bytes(for:request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.url.map(configuration.sameOrigin) == true else { throw IrodoriCatalogError.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        guard response.expectedContentLength <= Int64(maximum), expectedBytes.map({ response.expectedContentLength < 0 || response.expectedContentLength == Int64($0) }) ?? true else { throw IrodoriCatalogError.size }
        var output=Data();output.reserveCapacity(min(maximum,expectedBytes ?? 65536))
        for try await byte in stream {
            try Task.checkCancellation(); guard output.count < maximum else { throw IrodoriCatalogError.size }; output.append(byte)
            if output.count % 65536 == 0 { progress(output.count,expectedBytes ?? maximum) }
        }
        try Task.checkCancellation()
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        guard expectedBytes.map({output.count == $0}) ?? true else { throw IrodoriCatalogError.size }
        if let expectedHash { guard SHA256.hash(data:output).map({String(format:"%02x",$0)}).joined() == expectedHash else { throw IrodoriCatalogError.hash } }
        progress(output.count,expectedBytes ?? output.count);return output
    }
}

@MainActor final class IrodoriRemoteCatalogModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var entries: [IrodoriRemoteCatalogEntry] = []
    @Published var status = ""
    @Published var operationFailure: String?
    @Published private(set) var listRevision = 0
    @Published var busyID: String?
    @Published var auditionID: String?
    @Published var addedIDs = Set<String>()
    @Published var progress: Double = 0
    struct BatchCompletion: Equatable {
        let acquired: Int
        let failed: Int
    }
    @Published private(set) var batchCompletion: BatchCompletion?
    @Published private(set) var isBatchImporting = false
    @Published var batchLabel=""
    @Published var batchResults:[String:String]=[:]
    @Published var completedImports=Set<String>()
    private(set) var lastBatch:[IrodoriRemoteCatalogEntry]=[]
    var retryEntries:[IrodoriRemoteCatalogEntry]{lastBatch.filter{!completedImports.contains($0.id)}}
    let configuration: IrodoriRemoteCatalogConfiguration?
    private let client: IrodoriCatalogClient?
    private let store: IrodoriVoiceAssetStore
    private let realmProvider: () throws -> Realm
    private var job: Task<Void,Never>?
    private var player: AVAudioPlayer?
    private var ownsAudioSession = false
    private var active = true
    private var generation = 0
    private var committingImport=false
    init(configuration: IrodoriRemoteCatalogConfiguration? = .current, client: IrodoriCatalogClient? = nil, store: IrodoriVoiceAssetStore = .shared, realmProvider: @escaping () throws -> Realm = {try RealmUtil.GetRealm()}) {
        self.configuration=configuration; self.client=client ?? configuration.map{IrodoriCatalogClient($0)}; self.store=store;self.realmProvider=realmProvider
    }
    func reloadAdded() {
        guard let realm = try? realmProvider() else {return};realm.refresh()
        addedIDs=Set(realm.objects(RealmIrodoriVoiceAsset.self).filter("isDeleted = false").compactMap { row in
            guard let c = try? JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:Data(row.compatibilityJSON.utf8)),let info=c.catalogInfo,
                  self.entries.contains(where:{$0.id == info.catalogID && $0.voiceSHA256 == row.contentSHA256 && info.voiceSHA256 == row.contentSHA256}) else{return nil};return info.catalogID
        })
    }
    func load() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        active=true;cancel();guard let client else {operationFailure=IrodoriCatalogError.unconfigured.localizedDescription;return}
        busyID="list";let token=generation
        job=Task { [weak self] in
            guard let self else{return}
            defer {if generation==token {busyID=nil;job=nil}}
            do { let data=try await client.data(maximum:IrodoriRemoteCatalog.maximumManifestBytes);let value=try IrodoriRemoteCatalog.parse(data,configuration:client.configuration)
                try Task.checkCancellation();guard active,generation==token else{return};entries=value.entries
                let available=Dictionary(uniqueKeysWithValues:entries.map{($0.id,$0)})
                lastBatch=lastBatch.compactMap{available[$0.id]}
                completedImports.formIntersection(Set(available.keys))
                batchResults=batchResults.filter{available[$0.key] != nil}
                batchLabel=lastBatch.isEmpty ? "" : String(format: NSLocalizedString("IrodoriL10n_Downloaded_Incomplete_items_can_be_retried", value: "Downloaded: %@ / %@. Incomplete items can be retried.", comment: "Irodori and AI interface"), String(describing: lastBatch.filter{completedImports.contains($0.id)}.count), String(describing: lastBatch.count))
                listRevision += 1;reloadAdded();status=""
            } catch {if active,generation==token,!Task.isCancelled,!(error is CancellationError),(error as? URLError)?.code != .cancelled {operationFailure=message(error)}}
        }
    }
    private func message(_ error: Error) -> String {
        if case IrodoriCatalogError.http(let code) = error, code == 404 || code == 410 {
            return NSLocalizedString("IrodoriCatalog_RemovedReload",comment:"")
        }
        if error is CancellationError || (error as? URLError)?.code == .cancelled {return NSLocalizedString("IrodoriCatalog_Cancelled",comment:"")}
        return error.localizedDescription + "\n" + NSLocalizedString("IrodoriCatalog_NetworkHelp",comment:"")
    }
    func cancel() {isBatchImporting=false;generation += 1;job?.cancel();job=nil;player?.stop();player=nil;auditionID=nil;if !committingImport{busyID=nil};progress=0;if ownsAudioSession {try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation);ownsAudioSession=false}}
    func close() {active=false;dismissBatchCompletion();cancel()}
    func audition(_ entry:IrodoriRemoteCatalogEntry) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        if auditionID==entry.id {cancel();return};cancel()
        guard let client else{return};busyID=entry.id;auditionID=entry.id;let token=generation
        job=Task { [weak self] in
            guard let self else{return}
            defer {if generation==token {busyID=nil;job=nil}}
            do {
                let data=try await client.data(entry.referenceWav,maximum:16*1024*1024,expectedBytes:entry.referenceBytes,expectedHash:entry.referenceSHA256)
                try Task.checkCancellation();guard active,generation==token else{return}
                try StorefrontFeaturePolicy.requireOptionalFeatures()
                VoicevoxCacheGenerator.shared.stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Catalog_preview", value: "Catalog preview", comment: "Irodori and AI interface")))
                RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm:realm,stopAudioSession:true) }
                try AVAudioSession.sharedInstance().setCategory(.playback,mode:.spokenAudio,options:.duckOthers)
                try AVAudioSession.sharedInstance().setActive(true);ownsAudioSession=true
                let player=try AVAudioPlayer(data:data);guard player.duration>0,player.duration<=120 else{throw IrodoriCatalogError.invalid}
                self.player=player;player.delegate=self;guard player.play() else{throw IrodoriCatalogError.invalid};status=""
            }catch {if active,generation==token,!Task.isCancelled,!(error is CancellationError),(error as? URLError)?.code != .cancelled {cancel();operationFailure=message(error)}}
        }
    }
    func canImport(_ entry:IrodoriRemoteCatalogEntry) -> Bool {(configuration?.development == true && entry.termsStatus == "pending") || (entry.termsStatus == "approved" && entry.hasLicense)}
    func dismissBatchCompletion() {batchCompletion=nil}
    func importEntry(_ entry:IrodoriRemoteCatalogEntry) {runImports([entry], reportCompletion:false)}
    func importEntries(_ targets:[IrodoriRemoteCatalogEntry]) {runImports(targets, reportCompletion:true)}
    func cancelImports(){cancel();reloadAdded();batchLabel=NSLocalizedString("IrodoriL10n_Download_stopped_Completed_items_are_registered_Incomplete_items_can", value: "Download stopped. Completed items are registered. Incomplete items can be retried.", comment: "Irodori and AI interface")}
    private func runImports(_ targets:[IrodoriRemoteCatalogEntry], reportCompletion:Bool) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !committingImport else{return}
        dismissBatchCompletion();cancel()
        guard let client,!targets.isEmpty,Set(targets.map(\.id)).count==targets.count,targets.allSatisfy(canImport) else{operationFailure=IrodoriCatalogError.terms.localizedDescription;return}
        lastBatch=targets;for entry in targets{completedImports.remove(entry.id);batchResults.removeValue(forKey:entry.id)}
        let token=generation;busyID=targets[0].id;batchLabel="0 / \(targets.count)";isBatchImporting=reportCompletion
        job=Task { [weak self] in
            guard let self else{return}
            defer{if generation==token{isBatchImporting=false;busyID=nil;job=nil}}
            var interrupted = false
            for (index,entry) in targets.enumerated() {
                guard active,generation==token,!Task.isCancelled else{return}
                busyID=entry.id;progress=0;batchLabel=String(format: NSLocalizedString("IrodoriL10n_Text_bc03b3", value: "%@ / %@ · %@", comment: "Irodori and AI interface"), String(describing: index+1), String(describing: targets.count), String(describing: entry.name))
                do{try await importOne(entry,client:client,token:token);guard generation==token else{break};completedImports.insert(entry.id);batchResults[entry.id]=NSLocalizedString("IrodoriL10n_Downloaded", value: "Downloaded", comment: "Irodori and AI interface")}
                catch {guard generation==token else{break};batchResults[entry.id]=message(error);if case IrodoriCatalogError.http(let code) = error, code == 404 || code == 410 {status=message(error)};if error is CancellationError || (error as? URLError)?.code == .cancelled {interrupted=true;break}}
            }
            if active,generation==token,!Task.isCancelled {
                let acquired = targets.filter{completedImports.contains($0.id)}.count
                batchLabel=String(format: NSLocalizedString("IrodoriL10n_Downloaded_Incomplete_items_can_be_retried_0f1a66", value: "Downloaded: %@ / %@. Incomplete items can be retried.", comment: "Irodori and AI interface"), String(describing: acquired), String(describing: targets.count))
                if reportCompletion && !interrupted {batchCompletion = .init(acquired: acquired, failed: targets.count - acquired)}
                else if !interrupted, acquired == 0 { operationFailure = targets.first.flatMap { batchResults[$0.id] } }
            }
        }
    }
    private func importOne(_ entry:IrodoriRemoteCatalogEntry,client:IrodoriCatalogClient,token:Int)async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriCatalog-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:directory)}
        let info=entry.information(configuration:client.configuration)
        let compatibilityData=try await client.data(entry.compatibilityPath,maximum:65536)
        let compatibility=try JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:compatibilityData)
        guard compatibility.isValid else{throw IrodoriCatalogError.invalid}
        let data=try await client.data(entry.archive,maximum:32*1024*1024,expectedBytes:entry.archiveBytes,expectedHash:entry.archiveSHA256){[weak self] done,total in
            Task { @MainActor in if let self,self.generation==token,self.busyID==entry.id{self.progress=Double(done)/Double(max(1,total))} }
        }
        try Task.checkCancellation();guard active,generation==token else{throw CancellationError()}
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        let archive=directory.appendingPathComponent("voice."+IrodoriVoiceAssetStore.archiveExtension);try data.write(to:archive,options:.atomic)
        let configuration=try realmProvider().configuration,store=store
        committingImport=true
        defer{committingImport=false;if generation != token{busyID=nil}}
        let worker=Task.detached(priority:.utility){try store.importSharedVoices(realm:Realm(configuration:configuration),source:archive,catalogInfo:info,catalogCompatibility:compatibility)}
        _=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
        reloadAdded();completedImports.insert(entry.id);batchResults[entry.id]=NSLocalizedString("IrodoriL10n_Downloaded", value: "Downloaded", comment: "Irodori and AI interface")
        NotificationCenter.default.post(name:Notification.Name("IrodoriVoiceImportCompleted"),object:nil)
        try Task.checkCancellation();guard active,generation==token else{throw CancellationError()}
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player:AVAudioPlayer,successfully flag:Bool) {Task{@MainActor [weak self] in guard let self,self.player===player else{return};self.cancel()}}
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player:AVAudioPlayer,error:Error?) {Task{@MainActor [weak self] in guard let self,self.player===player else{return};self.cancel();self.operationFailure=error?.localizedDescription ?? IrodoriCatalogError.invalid.localizedDescription}}
}

@available(iOS 16,*) struct IrodoriRemoteVoiceCatalogView: View {
    @StateObject private var model:IrodoriRemoteCatalogModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selecting=false
    @State private var selected=Set<String>()
    @State private var batchConfirmation: IrodoriCatalogBatchSummary?
    @State private var confirmedEntries: [IrodoriRemoteCatalogEntry]?
    @State private var showBatchCompletion=false
    @State private var batchCompletion: IrodoriRemoteCatalogModel.BatchCompletion?
    @State private var confirming:IrodoriRemoteCatalogEntry?
    @State private var detail:IrodoriRemoteCatalogEntry?
    // Keep small enabled actions legible on both light and dark catalog backgrounds.
    private let actionTint=Color(uiColor:UIColor {traits in
        traits.userInterfaceStyle == .dark ? UIColor(red:0.45,green:0.72,blue:1,alpha:1):UIColor(red:0,green:0.32,blue:0.68,alpha:1)
    })
    init(model:IrodoriRemoteCatalogModel){_model=StateObject(wrappedValue:model)}
    private func confirmBatch(_ entries: [IrodoriRemoteCatalogEntry]) {
        guard !entries.isEmpty, model.busyID == nil else { return }
        batchConfirmation = .init(entries: entries, addedIDs: model.addedIDs)
    }

    private func batchConfirmationSheet(_ summary: IrodoriCatalogBatchSummary) -> some View {
        NavigationStack {
            List {
                Section {
                    Text(String(format: NSLocalizedString("IrodoriCatalog_BatchSelectionCount", comment: ""), summary.entries.count))
                        .accessibilityIdentifier("IrodoriCatalogBatchSelectionCount")
                    LabeledContent("IrodoriCatalog_BatchDownloadSize",
                                   value: ByteCountFormatter.string(fromByteCount: summary.archiveBytes, countStyle: .file))
                    if summary.alreadyAddedCount > 0 {
                        Text(String(format: NSLocalizedString("IrodoriCatalog_BatchDuplicateCount", comment: ""), summary.alreadyAddedCount))
                    }
                } footer: {
                    Text("IrodoriL10n_nRegistered_voices_are_not_applied_automatically_Completed_items_are_kept_even_if_interrupted")
                }
                Section("IrodoriCatalog_Terms") {
                    ForEach(summary.conditions) { condition in
                        Text(condition.description)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("IrodoriCatalogBatchTerms-\(condition.id)")
                        DisclosureGroup(String(format: NSLocalizedString("IrodoriCatalog_BatchConditionCount", comment: ""), condition.voices.count)) {
                                ForEach(condition.voices) { voice in
                                    VStack(alignment: .leading) {
                                        Text(voice.name)
                                        if !voice.provenanceDescription.isEmpty { Text(voice.provenanceDescription).font(.caption) }
                                    }
                                }
                            }
                    }
                }
            }
            .navigationTitle("IrodoriL10n_Download_selected_voices")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("IrodoriL10n_Cancel") { batchConfirmation = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("IrodoriL10n_Download") {
                        confirmedEntries = summary.entries
                        batchConfirmation = nil
                    }.accessibilityIdentifier("IrodoriCatalogBatchConfirm")
                }
            }
        }
    }

    var body:some View {
        List {
            if model.configuration?.development == true {Section {HStack(alignment:.top){Image(systemName:"exclamationmark.triangle");Text("IrodoriCatalog_Development").fixedSize(horizontal:false,vertical:true)}.font(.footnote)}}
            if model.entries.isEmpty && model.busyID == nil {Section {Button("IrodoriCatalog_Retry"){model.load()}.disabled(model.busyID != nil).accessibilityIdentifier("IrodoriCatalogReload")}}
            if !model.entries.isEmpty {Section {Text(String(format:NSLocalizedString("IrodoriCatalog_Count",comment:""),model.entries.count)).accessibilityIdentifier("IrodoriCatalogCount")}}
            ForEach(model.entries) {entry in
                HStack(alignment:.center,spacing:8) {
                    if selecting {
                        Button{if selected.contains(entry.id){selected.remove(entry.id)}else{selected.insert(entry.id)}}label:{Image(systemName:selected.contains(entry.id) ? "checkmark.square.fill":"square").frame(width:44,height:44)}
                            .disabled(model.busyID != nil || !model.canImport(entry))
                            .accessibilityLabel(entry.name+NSLocalizedString("IrodoriL10n_select", value: " — select", comment: "Irodori and AI interface"))
                            .accessibilityAddTraits(selected.contains(entry.id) ? .isSelected:[])
                            .accessibilityIdentifier("IrodoriCatalogSelect-"+entry.id)
                    }
                    VStack(alignment:.leading,spacing:2) {
                        Text(entry.name).font(.headline).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil:2)
                        if !entry.summary.isEmpty {Text(entry.summary).font(.caption).foregroundStyle(.primary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil:2).fixedSize(horizontal:false,vertical:true)}
                    }.accessibilityElement(children:.ignore)
                        .accessibilityLabel([entry.name,entry.summary].filter{!$0.isEmpty}.joined(separator:", "))
                        .accessibilityAddTraits(.isStaticText)
                        .frame(maxWidth:.infinity,alignment:.leading).layoutPriority(1)
                    let previewing = model.auditionID == entry.id
                    let importing = model.busyID == entry.id && !previewing
                    let actions=dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing:0)):AnyLayout(HStackLayout(spacing:0))
                    actions {
                        Button{model.audition(entry)} label:{
                            Image(systemName:SpeakerAuditionAppearance.symbol(active:previewing)).font(.system(size:22)).frame(width:44,height:44).contentShape(Rectangle())
                        }.accessibilityLabel(Text(LocalizedStringKey(previewing ? "SpeakerPicker_StopPreview":"IrodoriCatalog_Preview"))+Text(" "+entry.name))
                            .accessibilityValue(previewing ? NSLocalizedString(model.busyID==entry.id ? "IrodoriCatalog_PreviewProgress":"SpeakerPicker_PreviewActive",comment:""):"")
                            .accessibilityIdentifier("IrodoriCatalogPreview-"+entry.id).disabled(model.busyID != nil && !previewing)
                        Button{
                            if importing {model.cancel()} else {model.cancel();confirming=entry}
                        } label:{
                            Image(systemName:importing ? "xmark.circle":(model.batchResults[entry.id] != nil && !model.completedImports.contains(entry.id) ? "exclamationmark.circle":(model.addedIDs.contains(entry.id) ? "checkmark.circle":"arrow.down.circle")))
                                .font(.system(size:22)).frame(width:44,height:44).contentShape(Rectangle())
                        }.accessibilityLabel(Text(LocalizedStringKey(importing ? "IrodoriCatalog_Cancel":(model.addedIDs.contains(entry.id) ? "IrodoriCatalog_Added":"IrodoriCatalog_Import")))+Text(" "+entry.name))
                            .accessibilityValue(importing ? NSLocalizedString("IrodoriCatalog_ImportProgress",comment:"")+" "+model.progress.formatted(.percent.precision(.fractionLength(0))):(model.batchResults[entry.id] ?? ""))
                            .disabled(!importing && (model.busyID != nil || !model.canImport(entry))).accessibilityIdentifier("IrodoriCatalogImport-"+entry.id)
                        Button{detail=entry}label:{Image(systemName:"info.circle").font(.system(size:22)).frame(width:44,height:44).contentShape(Rectangle())}
                            .accessibilityLabel(Text("IrodoriCatalog_Details")+Text(" "+entry.name))
                            .accessibilityValue(model.batchResults[entry.id] ?? "")
                            .accessibilityIdentifier("IrodoriCatalogDetails-"+entry.id)
                    }.fixedSize()
                }.overlay(alignment:.bottom) {
                    if model.busyID==entry.id {
                        ProgressView(value:model.auditionID==entry.id ? nil:model.progress).progressViewStyle(.linear)
                            .frame(height:2).offset(y:2).allowsHitTesting(false)
                            // VoiceOver gets progress on the 44pt stop/cancel action, not this thin visual bar.
                            .accessibilityHidden(true)
                    }
                }.buttonStyle(.borderless)
                    .listRowInsets(EdgeInsets(top:4,leading:16,bottom:4,trailing:16))
            }
        }.tint(actionTint).navigationTitle(Text("IrodoriCatalog_Title")).accessibilityIdentifier("IrodoriVoiceCatalog")
        .toolbar {ToolbarItemGroup(placement:.primaryAction) {
            if selecting {Button(NSLocalizedString("IrodoriL10n_Select_all_not_added", value: "Select all not added", comment: "Irodori and AI interface")){selected=Set(model.entries.filter{!model.addedIDs.contains($0.id) && model.canImport($0)}.map(\.id))}.disabled(model.busyID != nil).foregroundStyle(model.busyID != nil ? Color.secondary:actionTint)}
            Button(selecting ? NSLocalizedString("IrodoriL10n_Finish_selecting", value: "Finish selecting", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_Select", value: "Select", comment: "Irodori and AI interface")){selecting.toggle();selected=[]}.disabled(model.busyID != nil).foregroundStyle(model.busyID != nil ? Color.secondary:actionTint).accessibilityIdentifier("IrodoriCatalogBatchSelect")
        }}
        .safeAreaInset(edge:.bottom) {if selecting || !model.batchLabel.isEmpty {VStack(alignment:.leading,spacing:6) {
            if !model.batchLabel.isEmpty{Text(model.batchLabel).font(.caption).fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("IrodoriCatalogBatchProgress")}
            HStack {
                if model.busyID != nil {Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){model.cancelImports()}}
                else {
                    if selecting{Button(String(format: NSLocalizedString("IrodoriL10n_Download_selected", value: "Download selected (%@)…", comment: "Irodori and AI interface"), String(describing: selected.count))){confirmBatch(model.entries.filter { selected.contains($0.id) })}.disabled(selected.isEmpty).foregroundStyle(selected.isEmpty ? Color.secondary:actionTint).accessibilityIdentifier("IrodoriCatalogBatchImport")}
                    if !model.retryEntries.isEmpty{Button(String(format: NSLocalizedString("IrodoriL10n_Retry_incomplete", value: "Retry incomplete (%@)…", comment: "Irodori and AI interface"), String(describing: model.retryEntries.count))){selected=Set(model.retryEntries.map(\.id));selecting=true;confirmBatch(model.retryEntries)}.accessibilityIdentifier("IrodoriCatalogBatchRetry")}
                }
            }
        }.padding(8).frame(maxWidth:.infinity,alignment:.leading).background(Color(uiColor:.systemBackground)).tint(actionTint)}}
        .sheet(item: $batchConfirmation, onDismiss: {
            guard let entries = confirmedEntries else { return }
            confirmedEntries = nil
            model.importEntries(entries)
        }, content: batchConfirmationSheet)
        .accessibilityHidden(model.isBatchImporting)
        .overlay {
            if model.isBatchImporting {
                ZStack {
                    Color.black.opacity(0.18).ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 14) {
                        Text("IrodoriCatalog_BatchDownloading").font(.headline)
                        ProgressView(value: model.progress)
                        Text(model.batchLabel).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("IrodoriCatalogBatchLiveProgress")
                        Button("IrodoriCatalog_Cancel") { model.cancelImports() }
                            .accessibilityIdentifier("IrodoriCatalogBatchCancel")
                    }
                    .padding(20).frame(maxWidth: 440, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .padding()
                }
            }
        }
        .alert(
            batchCompletion.map { result in
                result.acquired == 0 ? NSLocalizedString("IrodoriCatalog_BatchNoneAcquired", comment: "") :
                    String(format: NSLocalizedString("IrodoriCatalog_BatchAcquiredCount", comment: ""), String(result.acquired))
            } ?? "",
            isPresented: $showBatchCompletion, presenting: batchCompletion
        ) {
            _ in Button("OK", role: .cancel) {}
        } message: { result in
            if result.failed > 0 {
                let count = String(format: NSLocalizedString("IrodoriCatalog_BatchFailedCount", comment: ""), String(result.failed))
                Text(model.status.isEmpty ? count : count + "\n" + model.status)
            }
        }
        .operationErrorAlert($model.operationFailure)
        .onChange(of: model.batchCompletion) { result in
            batchCompletion = result
            showBatchCompletion = result != nil
        }
        // Status belongs outside List content: inserting/removing a section above a
        // scrolled row changed both content geometry and estimated scroll position.
        .overlay(alignment:.top) {
            if !model.entries.isEmpty && !model.status.isEmpty {
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        Button("IrodoriCatalog_Retry"){model.load()}.disabled(model.busyID != nil).accessibilityIdentifier("IrodoriCatalogReload")
                        Spacer()
                        Button("IrodoriCatalog_Close"){model.status=""}
                    }
                }.padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)).padding()
            }
        }
        .overlay {if model.busyID=="list" {VStack{ProgressView();Button("IrodoriCatalog_Cancel"){model.cancel()}}.padding().background(.regularMaterial)}}
        .task{model.load()}.onDisappear{model.close()}
        .onReceive(NotificationCenter.default.publisher(for:StorefrontFeaturePolicy.changed)){_ in
            if StorefrontFeaturePolicy.isRestricted {model.cancel()}
        }
        .onChange(of:model.listRevision){_ in
            selected.formIntersection(Set(model.entries.map(\.id)))
            confirming=nil;detail=nil;confirmedEntries=nil;batchConfirmation=nil
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)){_ in model.cancel()}
        .onReceive(NotificationCenter.default.publisher(for:AVAudioSession.interruptionNotification)){_ in model.cancel()}
        .alert("IrodoriCatalog_ConfirmTitle",isPresented:Binding(get:{confirming != nil},set:{if !$0 {confirming=nil}})) {
            if let entry=confirming {Button("IrodoriCatalog_Import"){model.importEntry(entry);confirming=nil}}
            Button("IrodoriCatalog_Cancel",role:.cancel){confirming=nil}
        } message: {
            if let entry=confirming {Text(entry.name+"\n"+(model.addedIDs.contains(entry.id) ? NSLocalizedString("IrodoriCatalog_DuplicateNotice",comment:"")+"\n":"")+(entry.termsStatus=="pending" ? NSLocalizedString("IrodoriCatalog_PendingNotice",comment:""):entry.termsDescription)+"\n"+NSLocalizedString("IrodoriCatalog_NoAdoption",comment:""))}
        }
        .sheet(item:$detail) {entry in NavigationStack{List{Section{Text(entry.name).font(.headline);if !entry.description.isEmpty {Text(entry.description)};if let result=model.batchResults[entry.id],!result.isEmpty {Text(result).fixedSize(horizontal:false,vertical:true)}};Section("IrodoriCatalog_Attributes"){ForEach(entry.attributes.keys.sorted(),id:\.self){key in if let value=entry.attributes[key],!value.isEmpty {LabeledContent(LocalizedStringKey("IrodoriCatalog_"+key),value:key == "gender_impression" ? (SpeakerGenderImpression(rawValue:SpeakerGenderImpression.normalized(value))?.title ?? ""):value)}}};Section("IrodoriCatalog_Provenance"){Text(entry.provenanceDescription).font(.caption)};Section("IrodoriCatalog_Terms"){Text(entry.termsDescription).font(.caption)}}.navigationTitle(Text("IrodoriCatalog_Details")).toolbar{ToolbarItem(placement:.confirmationAction){Button("IrodoriCatalog_Close"){detail=nil}}}}.onAppear{model.cancel()}}
    }
}
#endif
