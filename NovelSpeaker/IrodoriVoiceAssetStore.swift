import Foundation
import UniformTypeIdentifiers
import CryptoKit
import RealmSwift
import IceCream
import CloudKit
import SSZipArchive
import zlib

struct IrodoriAssetFailure: LocalizedError {
    let code: String
    var errorDescription: String? {
        switch code {
        case "deleted": return NSLocalizedString("IrodoriL10n_The_selected_Irodori_TTS_voice_was_deleted", value: "The selected Irodori-TTS voice was deleted.", comment: "Irodori and AI interface")
        case "missing": return NSLocalizedString("IrodoriL10n_The_selected_Irodori_TTS_voice_is_not_on_this_device", value: "The selected Irodori-TTS voice is not on this device.", comment: "Irodori and AI interface")
        case "incompatible": return NSLocalizedString("IrodoriL10n_The_selected_voice_is_incompatible_with_the_current_Irodori_model", value: "The selected voice is incompatible with the current Irodori model.", comment: "Irodori and AI interface")
        case "immutable": return NSLocalizedString("IrodoriL10n_Audio_content_cannot_be_changed_under_the_same_voice_ID_Register_it", value: "Audio content cannot be changed under the same voice ID. Register it as a different voice.", comment: "Irodori and AI interface")
        case "model": return NSLocalizedString("IrodoriL10n_The_Irodori_TTS_main_model_has_not_been_downloaded_or_cannot_be_read", value: "The Irodori-TTS main model has not been downloaded or cannot be read.", comment: "Irodori and AI interface")
        default: return NSLocalizedString("IrodoriL10n_The_Irodori_TTS_voice_data_is_corrupt_or_in_an_unsupported_format", value: "The Irodori-TTS voice data is corrupt or in an unsupported format.", comment: "Irodori and AI interface")
        }
    }
}

/// Bounded GGUF metadata reader. Tensor bytes are never loaded for inspection.
enum IrodoriGGUF {
    struct Metadata: Equatable {
        var strings: [String: String] = [:]
        var integers: [String: UInt64] = [:]
    }
    private final class Reader {
        let file: FileHandle
        let length: UInt64
        var position: UInt64 = 0
        init(_ url: URL) throws {
            file = try FileHandle(forReadingFrom: url)
            length = try file.seekToEnd(); try file.seek(toOffset: 0)
        }
        deinit { try? file.close() }
        func bytes(_ count: Int) throws -> Data {
            try Task.checkCancellation()
            guard count >= 0, count <= 1024 * 1024, position + UInt64(count) <= min(length, 64 * 1024 * 1024),
                  let result = try file.read(upToCount: count), result.count == count else { throw IrodoriAssetFailure(code: "format") }
            position += UInt64(count); return result
        }
        func number(_ bytes: Int) throws -> UInt64 {
            let data = try self.bytes(bytes)
            return data.enumerated().reduce(0) { $0 | (UInt64($1.element) << ($1.offset * 8)) }
        }
        func skip(_ count: UInt64) throws {
            try Task.checkCancellation()
            guard count <= length, position <= length - count, position + count <= 64 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
            position += count; try file.seek(toOffset: position)
        }
        func string(keep: Bool = true, maximum: UInt64 = 1024 * 1024) throws -> String {
            let count = try number(8)
            guard count <= maximum else { throw IrodoriAssetFailure(code: "format") }
            if !keep { try skip(count); return "" }
            guard let result = String(data: try bytes(Int(count)), encoding: .utf8) else { throw IrodoriAssetFailure(code: "format") }
            return result
        }
        func value(_ type: UInt64, depth: Int = 0, keep: Bool) throws -> (String?, UInt64?) {
            guard depth < 8 else { throw IrodoriAssetFailure(code: "format") }
            switch type {
            case 0, 1, 7: return (nil, try number(1))
            case 2, 3: return (nil, try number(2))
            case 4, 5: return (nil, try number(4))
            case 6: try skip(4); return (nil, nil)
            case 8: return (try string(keep: keep), nil)
            case 10, 11: return (nil, try number(8))
            case 12: try skip(8); return (nil, nil)
            case 9:
                let element = try number(4), count = try number(8)
                guard count <= 1_000_000 else { throw IrodoriAssetFailure(code: "format") }
                let widths: [UInt64: UInt64] = [0:1,1:1,2:2,3:2,4:4,5:4,6:4,7:1,10:8,11:8,12:8]
                if let width = widths[element] { try skip(count * width) }
                else { for _ in 0..<count { try autoreleasepool { _ = try value(element, depth: depth + 1, keep: false) } } }
                return (nil, nil)
            default: throw IrodoriAssetFailure(code: "format")
            }
        }
    }
    static func read(_ url: URL, voice: Bool = false) throws -> Metadata {
        let r = try Reader(url)
        guard try r.bytes(4) == Data("GGUF".utf8), [2,3].contains(try r.number(4)) else { throw IrodoriAssetFailure(code: "format") }
        let tensors = try r.number(8), count = try r.number(8)
        guard count <= 100000, tensors > 0, tensors <= (voice ? 4 : 100000) else { throw IrodoriAssetFailure(code: "format") }
        let wanted: Set<String> = ["general.architecture", "general.source.url", "general.alignment", "speech.layout", "speech.requires", "irodori-tts.flow", "irodori-tts.sampler.default_steps", "irodori-tts.codec.sha256", "irodori-tts-voice.source", "irodori-tts-voice.codec_sha256", "irodori-tts-voice.model"]
        var result = Metadata()
        for _ in 0..<count {
            try autoreleasepool {
                let key = try r.string(maximum: 1024), type = try r.number(4)
                let value = try r.value(type, keep: wanted.contains(key))
                if wanted.contains(key) {
                    if let string = value.0 { result.strings[key] = string }
                    if let integer = value.1 { result.integers[key] = integer }
                }
            }
        }
        if voice {
            guard result.strings["general.architecture"] == "irodori-tts-voice", tensors == 1 else { throw IrodoriAssetFailure(code: "format") }
            let name = try r.string(maximum: 128), dimensions = try r.number(4)
            guard dimensions == 2 else { throw IrodoriAssetFailure(code: "format") }
            let width = try r.number(8), rows = try r.number(8), type = try r.number(4), offset = try r.number(8)
            guard width > 0, rows > 0, width <= 1_000_000, rows <= 1_000_000, type == 0,
                  name == (result.strings["irodori-tts-voice.source"] == "embedding" ? "speaker" : "latent") else { throw IrodoriAssetFailure(code: "format") }
            let alignment = result.integers["general.alignment"] ?? 32
            guard alignment > 0, alignment <= 4096, alignment & (alignment - 1) == 0 else { throw IrodoriAssetFailure(code: "format") }
            let start = (r.position + alignment - 1) / alignment * alignment
            let bytes = width * rows * 4
            guard offset <= r.length, start <= r.length - offset, bytes <= r.length - offset - start else { throw IrodoriAssetFailure(code: "format") }
        }
        return result
    }
}

/// Provenance only. Never used to decide voice/model compatibility or audio cache identity.
struct IrodoriVoiceGenerationRecipe: Codable, Equatable, Sendable {
    let version: Int
    let caption: String
    let text: String
    let nativeTexts: [String]
    let seed: Int64
    let steps: Int64
    let effectiveFloatOptions: [String: Double]
    let modelSHA256: String
    let modelBytes: UInt64
    let runtimeVersion: String
    let speechCommit: String
    let chunkPolicy: String

    var isValid: Bool {
        version == 1 && caption.count <= 500 && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= 80 &&
        !nativeTexts.isEmpty && nativeTexts.count <= 80 && nativeTexts.allSatisfy { !$0.isEmpty && $0.count <= 80 } &&
        nativeTexts.reduce(0, { $0 + $1.count }) <= 80 &&
        (0...9_007_199_254_740_991).contains(seed) && (1...128).contains(steps) &&
        IrodoriVoiceCompatibility.validHash(modelSHA256) && modelBytes > 0 && modelBytes <= 8 * 1024 * 1024 * 1024 &&
        runtimeVersion.utf8.count <= 64 && speechCommit.utf8.count <= 64 && chunkPolicy.utf8.count <= 128 &&
        effectiveFloatOptions.count <= 8 && effectiveFloatOptions.allSatisfy { $0.key.utf8.count <= 64 && $0.value.isFinite && abs($0.value) <= 1_000_000 } &&
        ((try? JSONEncoder().encode(self).count) ?? Int.max) <= 16384
    }
}

/// Catalog provenance, not a voice/model compatibility constraint or cache identity.
/// Kept inside the existing JSON payload so sync, backups and voice archives preserve it.
struct IrodoriCatalogProvenance: Codable, Equatable, Sendable {
    let version: Int
    let catalogID: String
    let catalogURL: String
    let internalVoiceID: String
    let voiceSHA256: String
    let entryJSON: String
    var isValid: Bool {
        version == 1 && !catalogID.isEmpty && catalogID.utf8.count <= 128 && catalogURL.utf8.count <= 2048 &&
        URL(string: catalogURL)?.user == nil && URL(string: catalogURL)?.password == nil &&
        ["https", "http"].contains(URL(string: catalogURL)?.scheme ?? "") &&
        UUID(uuidString: internalVoiceID)?.uuidString.lowercased() == internalVoiceID &&
        IrodoriVoiceCompatibility.validHash(voiceSHA256) && entryJSON.utf8.count <= 32768 &&
        ((try? JSONSerialization.jsonObject(with: Data(entryJSON.utf8))) as? [String: Any]) != nil
    }
}

struct IrodoriVoiceCompatibility: Codable, Equatable {
    let source: String
    let codecSHA256: String
    let checkpoint: String
    let layout: Int
    let minimumRuntime: String
    var generationRecipe: IrodoriVoiceGenerationRecipe? = nil
    var catalogInfo: IrodoriCatalogProvenance? = nil
    private enum CodingKeys: String, CodingKey { case source, codecSHA256, checkpoint, layout, minimumRuntime, generationRecipe, catalogInfo }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        codecSHA256 = try c.decode(String.self, forKey: .codecSHA256)
        checkpoint = try c.decode(String.self, forKey: .checkpoint)
        layout = try c.decode(Int.self, forKey: .layout)
        minimumRuntime = try c.decode(String.self, forKey: .minimumRuntime)
        // Unknown/malformed provenance must not disable a valid existing voice.
        if let recipe = try? c.decode(IrodoriVoiceGenerationRecipe.self, forKey: .generationRecipe), recipe.isValid { generationRecipe = recipe }
        if let info = try? c.decode(IrodoriCatalogProvenance.self, forKey: .catalogInfo), info.isValid { catalogInfo = info }
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.codecSHA256 == rhs.codecSHA256 && lhs.checkpoint == rhs.checkpoint && lhs.layout == rhs.layout && lhs.minimumRuntime == rhs.minimumRuntime
    }
    init(metadata: IrodoriGGUF.Metadata) throws {
        let rawLayout = metadata.integers["speech.layout"] ?? 0
        guard [1,2].contains(rawLayout) else { throw IrodoriAssetFailure(code: "format") }
        layout = Int(rawLayout)
        source = metadata.strings["irodori-tts-voice.source"] ?? (layout == 1 ? "references" : "")
        codecSHA256 = (metadata.strings["irodori-tts-voice.codec_sha256"] ?? "").lowercased()
        checkpoint = metadata.strings["irodori-tts-voice.model"] ?? ""
        minimumRuntime = metadata.strings["speech.requires"] ?? (layout == 1 ? "0.7.0" : "")
        guard [1,2].contains(layout), Self.version(minimumRuntime) != nil,
              (source == "references" && Self.validHash(codecSHA256)) || (source == "embedding" && !checkpoint.isEmpty) else { throw IrodoriAssetFailure(code: "format") }
    }
    static func validHash(_ value: String) -> Bool { value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
    private static func version(_ value: String) -> [Int]? {
        let items = value.split(separator: ".").map { Int($0) }
        guard items.count == 3, items.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        return items.map { $0! }
    }
    var isValid: Bool {
        [1,2].contains(layout) && Self.version(minimumRuntime) != nil &&
        ((source == "references" && Self.validHash(codecSHA256)) || (source == "embedding" && !checkpoint.isEmpty))
    }
    func accepts(model: IrodoriGGUF.Metadata, runtime: String) -> Bool {
        guard isValid, let required = Self.version(minimumRuntime), let available = Self.version(runtime),
              !available.lexicographicallyPrecedes(required) else { return false }
        if source == "references" { return codecSHA256 == model.strings["irodori-tts.codec.sha256"]?.lowercased() }
        return checkpoint == model.strings["general.source.url"]
    }
}

final class IrodoriVoiceAssetStore: RealmObserverResetDelegate, @unchecked Sendable {
    static let shared = IrodoriVoiceAssetStore()
    // Stable, non-Realm identity. Backups/share of speaker settings retain this
    // versioned identifier; legacy empty/irodori aliases resolve to the same v1.
    static let defaultVoiceIdentifier = "irodori-builtin-default-v1"
    static func isUnselectedVoice(_ id: String) -> Bool { id.isEmpty || id == "irodori" || id == defaultVoiceIdentifier }
    static var bundledVoiceDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("IrodoriDefaultVoice-v1", isDirectory: true) }
    struct BundledVoiceManifest: Decodable {
        let version: Int
        let semanticID: String
        let voiceSHA256: String
        let voiceBytes: UInt64
        let compatibility: IrodoriVoiceCompatibility
    }
    static let archiveExtension = "novelspeaker-voice+zip"
    static let archiveTypeIdentifier = "com.limuraproducts.novelspeaker.voicearchive"
    static var archiveContentType: UTType { UTType(exportedAs: archiveTypeIdentifier, conformingTo: .zip) }
    static var voiceFileContentType: UTType { UTType(filenameExtension: "gguf", conformingTo: .data)! }
    static func isVoiceArchive(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == archiveExtension
    }

    static let maximumVoiceBytes: UInt64 = 32 * 1024 * 1024
    struct Record: Codable, Equatable {
        let id: String
        var displayName: String
        let contentSHA256: String
        let compatibility: IrodoriVoiceCompatibility
        var isDeleted: Bool
        var updatedDate: Date
    }
    private struct Snapshot { let record: Record; let url: URL?; let identityValid: Bool }
    private struct Identity: Codable, Equatable { let hash: String; let compatibility: IrodoriVoiceCompatibility }
    private struct IdentityLedger: Codable { let version: Int; var identities: [String: Identity] }
    enum State: String { case ready, missing, deleted, corrupt, incompatible; case modelMissing = "model", conflict = "immutable" }
    struct Input: Sendable {
        let model: URL
        let modelSHA256: String
        let voice: URL?
        let voiceSHA256: String
        let instructions: String
        let signature: String
        let isV5: Bool
        let playbackSteps: Int64
        var pdd = false
    }
    private struct FileRecord { let stamp: String; let hash: String; let metadata: IrodoriGGUF.Metadata; let validatedVoice: Bool }
    private let lock = NSLock()
    private var snapshots: [String: Snapshot] = [:]
    private var initialized = false
    private var files: [String: FileRecord] = [:]
    private var token: NotificationToken?
    private var identities: [String: Identity]?
    private var ledgerFailed = false
    private let mutationLock = NSRecursiveLock()
    private var deletionIDsCache: Set<String>?
    private var voiceUsers: [String: Int] = [:]
    private var cleanupConfigurations: [String: Realm.Configuration] = [:]
    private let identityURL: URL
    let originalsDirectory: URL
    init(originalsDirectory: URL? = nil) {
        self.originalsDirectory = originalsDirectory ?? IrodoriConfiguration.directory.appendingPathComponent("LocalOriginals", isDirectory: true)
        identityURL = self.originalsDirectory.appendingPathExtension("identities.json")
    }
    /// Local write-once binding survives mutable cloud rows and observer resets.
    /// First observation establishes trust; a fresh device cannot detect an earlier remote replacement.
    private func bindIdentity(_ records: [Record]) throws {
        lock.lock(); defer { lock.unlock() }
        guard !ledgerFailed else { throw IrodoriAssetFailure(code: "immutable") }
        if identities == nil {
            do {
                if FileManager.default.fileExists(atPath: identityURL.path) {
                    let size = try Self.stamp(identityURL).1
                    guard size <= 32 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "immutable") }
                    let ledger = try JSONDecoder().decode(IdentityLedger.self, from: Data(contentsOf: identityURL))
                    guard ledger.version == 1, ledger.identities.count <= 100000,
                          ledger.identities.allSatisfy({ Self.canonicalID($0.key) == $0.key && Self.validRecordHash($0.value.hash) && $0.value.compatibility.isValid }) else { throw IrodoriAssetFailure(code: "immutable") }
                    identities = ledger.identities
                } else { identities = [:] }
            } catch { ledgerFailed = true; throw IrodoriAssetFailure(code: "immutable") }
        }
        var next = identities!; var changed = false
        for record in records {
            let identity = Identity(hash: record.contentSHA256, compatibility: record.compatibility)
            if let old = next[record.id] { guard old == identity else { throw IrodoriAssetFailure(code: "immutable") } }
            else { next[record.id] = identity; changed = true }
        }
        if changed {
            guard next.count <= 100000 else { throw IrodoriAssetFailure(code: "immutable") }
            try FileManager.default.createDirectory(at: identityURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(IdentityLedger(version: 1, identities: next)).write(to: identityURL, options: .atomic)
            var local = identityURL; var values = URLResourceValues(); values.isExcludedFromBackup = true; try? local.setResourceValues(values)
            identities = next
        }
    }
    static var runtimeVersion: String {
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        return String(cString: speech_version())
        #else
        return "0.0.0"
        #endif
    }
    static func canonicalID(_ value: String) -> String? {
        guard value.utf8.allSatisfy({ $0 < 128 }), let uuid = UUID(uuidString: value) else { return nil }
        return uuid.uuidString.lowercased()
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func streamHash(_ url: URL, maximum: UInt64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256(); var total: UInt64 = 0
        while true {
            let more = try autoreleasepool { () throws -> Bool in
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: 65536), !data.isEmpty else { return false }
                total += UInt64(data.count)
                guard total <= maximum else { throw IrodoriAssetFailure(code: "format") }
                hash.update(data: data); return true
            }
            if !more { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func stamp(_ url: URL) throws -> (String, UInt64) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let bytes = attributes[.size] as? NSNumber else { throw IrodoriAssetFailure(code: "missing") }
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        return ("\(bytes.uint64Value)|\(date)|\(String(describing: attributes[.systemFileNumber]))", bytes.uint64Value)
    }
    private func file(_ url: URL, maximum: UInt64, voice: Bool = false, rawAllowed: Bool = false, cachedOnly: Bool = false, announceAvailability: Bool = true) throws -> FileRecord {
        let stamp = try Self.stamp(url)
        guard stamp.1 > 0, stamp.1 <= maximum else { throw IrodoriAssetFailure(code: "format") }
        lock.lock(); let cached = files[url.path]; lock.unlock()
        if let cached, cached.stamp == stamp.0, !voice || cached.validatedVoice { return cached }
        if cachedOnly { throw IrodoriAssetFailure(code: "notPrepared") }
        let hash = try Self.streamHash(url, maximum: maximum)
        let metadata: IrodoriGGUF.Metadata
        if rawAllowed { metadata = (try? IrodoriGGUF.read(url)) ?? IrodoriGGUF.Metadata() }
        else { metadata = try IrodoriGGUF.read(url, voice: voice) }
        guard try Self.stamp(url).0 == stamp.0 else { throw IrodoriAssetFailure(code: "corrupt") }
        let value = FileRecord(stamp: stamp.0, hash: hash, metadata: metadata, validatedVoice: voice)
        lock.lock(); files[url.path] = value; lock.unlock()
        if announceAvailability { VoicevoxCacheAvailabilityChanges.changed() }
        return value
    }
    static func record(_ object: RealmIrodoriVoiceAsset) throws -> Record {
        guard canonicalID(object.id) == object.id, validRecordHash(object.contentSHA256),
              let data = object.compatibilityJSON.data(using: .utf8), let compatibility = try? JSONDecoder().decode(IrodoriVoiceCompatibility.self, from: data), compatibility.isValid else { throw IrodoriAssetFailure(code: "corrupt") }
        return Record(id: object.id, displayName: object.displayName, contentSHA256: object.contentSHA256,
                      compatibility: compatibility, isDeleted: object.isDeleted, updatedDate: object.updatedDate)
    }
    private static func validRecordHash(_ value: String) -> Bool { IrodoriVoiceCompatibility.validHash(value) }
    func refresh(realm: Realm) {
        var values: [String: Snapshot] = [:]
        let rows = realm.objects(RealmIrodoriVoiceAsset.self).compactMap { object -> (Record, URL?)? in
            guard let record = try? Self.record(object) else { return nil }; return (record, object.voiceFile?.filePath)
        }
        // One atomic ledger write for a normal multi-record cloud/bootstrap refresh.
        try? bindIdentity(rows.map { $0.0 })
        for (record, url) in rows {
            let valid: Bool
            do { try bindIdentity([record]); valid = true } catch { valid = false }
            values[record.id] = Snapshot(record: record, url: url, identityValid: valid)
        }
        lock.lock(); snapshots = values; initialized = true; lock.unlock()
        IrodoriVoiceIdentity.invalidatePlanningSignatures()
    }
    func startObserving() {
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        RestartObservers()
    }
    func StopObservers() {
        token?.invalidate(); token = nil
        lock.lock(); initialized = false; snapshots.removeAll(); lock.unlock()
        IrodoriVoiceIdentity.invalidatePlanningSignatures()
    }
    func RestartObservers() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.RestartObservers() }; return }
        token?.invalidate()
        RealmUtil.RealmBlock { realm in
            refresh(realm: realm)
            token = realm.objects(RealmIrodoriVoiceAsset.self).observe { [weak self] _ in self?.refresh(realm: realm) }
        }
    }
    private func snapshot(_ id: String) -> Snapshot? {
        lock.lock(); let ready = initialized; lock.unlock()
        if !ready { RealmUtil.RealmBlock { refresh(realm: $0) } }
        lock.lock(); defer { lock.unlock() }; return snapshots[id]
    }
    func prepareModel(configuration: IrodoriConfiguration = .current) throws {
        guard !configuration.model.isEmpty else { return }
        _ = try file(IrodoriConfiguration.directory.appendingPathComponent(configuration.model), maximum: 8 * 1024 * 1024 * 1024)
        // Prepare the tiny immutable built-in asset too; availability/color checks
        // must continue to use cached hashes instead of hashing from the display path.
        if let directory = Self.bundledVoiceDirectory {
            _ = try file(directory.appendingPathComponent("default.voice.gguf"), maximum: Self.maximumVoiceBytes, voice: true)
        }
    }
    func resolve(voiceIdentifier: String? = nil, configuration: IrodoriConfiguration = .current, cachedOnly: Bool = false, includeBundledDefault: Bool = true) throws -> Input {
        try resolve(voiceIdentifier: voiceIdentifier, configuration: configuration, cachedOnly: cachedOnly,
                    includeBundledDefault: includeBundledDefault, prepareVoiceForReader: false)
    }

    private func resolve(voiceIdentifier: String?, configuration: IrodoriConfiguration, cachedOnly: Bool,
                         includeBundledDefault: Bool, prepareVoiceForReader: Bool) throws -> Input {
        try Task.checkCancellation()
        let modelURL = IrodoriConfiguration.directory.appendingPathComponent(configuration.model)
        func loadModel() throws -> FileRecord {
            guard !configuration.model.isEmpty else { throw IrodoriAssetFailure(code: "model") }
            do { return try file(modelURL, maximum: 8 * 1024 * 1024 * 1024, cachedOnly: cachedOnly) }
            catch is CancellationError { throw CancellationError() }
            catch { throw IrodoriAssetFailure(code: "model") }
        }
        // Startup prepares the model. The reader may prepare a needed registered
        // voice, but must never hash the main model or load any native engine.
        let preparedModel = prepareVoiceForReader ? try loadModel() : nil
        let identifier = voiceIdentifier ?? "irodori"
        if try deletedVoiceIDs().contains(identifier) { throw IrodoriAssetFailure(code: "deleted") }
        let voiceURL: URL?; let voiceHash: String; var binding: IrodoriVoiceCompatibility?
        if Self.isUnselectedVoice(identifier) {
            if !configuration.reference.isEmpty {
                let url = IrodoriConfiguration.directory.appendingPathComponent(configuration.reference)
                voiceURL = url
                voiceHash = try file(url, maximum: 256 * 1024 * 1024, rawAllowed: true, cachedOnly: cachedOnly).hash
            }
            else if !includeBundledDefault {
                // Description-based voice creation intentionally runs unconditioned.
                // Explicit temporary-reference audition supplies its own voice below.
                voiceURL = nil; voiceHash = "none"
            } else {
                guard let directory = Self.bundledVoiceDirectory else { throw IrodoriAssetFailure(code: "missing") }
                let manifestURL = directory.appendingPathComponent("manifest.json")
                guard try Self.stamp(manifestURL).1 <= 16384 else { throw IrodoriAssetFailure(code: "corrupt") }
                let manifest = try JSONDecoder().decode(BundledVoiceManifest.self, from: Data(contentsOf: manifestURL))
                guard manifest.version == 1, manifest.semanticID == Self.defaultVoiceIdentifier,
                      manifest.compatibility.isValid, Self.validRecordHash(manifest.voiceSHA256) else { throw IrodoriAssetFailure(code: "corrupt") }
                let url = directory.appendingPathComponent("default.voice.gguf")
                let value = try file(url, maximum: Self.maximumVoiceBytes, voice: true, cachedOnly: cachedOnly)
                guard try Self.stamp(url).1 == manifest.voiceBytes, value.hash == manifest.voiceSHA256,
                      try IrodoriVoiceCompatibility(metadata: value.metadata) == manifest.compatibility else { throw IrodoriAssetFailure(code: "corrupt") }
                voiceURL = url; voiceHash = value.hash; binding = manifest.compatibility
            }
        } else {
            guard let id = Self.canonicalID(identifier), let asset = snapshot(id) else { throw IrodoriAssetFailure(code: "missing") }
            guard asset.identityValid else { throw IrodoriAssetFailure(code: "immutable") }
            guard !asset.record.isDeleted else { throw IrodoriAssetFailure(code: "deleted") }
            guard let url = asset.url, FileManager.default.isReadableFile(atPath: url.path) else { throw IrodoriAssetFailure(code: "missing") }
            let value = try file(url, maximum: Self.maximumVoiceBytes, voice: true,
                                 cachedOnly: cachedOnly && !prepareVoiceForReader, announceAvailability: !prepareVoiceForReader)
            guard value.hash == asset.record.contentSHA256, try IrodoriVoiceCompatibility(metadata: value.metadata) == asset.record.compatibility else { throw IrodoriAssetFailure(code: "corrupt") }
            binding = asset.record.compatibility
            voiceURL = url; voiceHash = value.hash
        }
        let model = try preparedModel ?? loadModel()
        guard model.metadata.strings["general.architecture"] == "irodori-tts" else { throw IrodoriAssetFailure(code: "model") }
        if let binding, !binding.accepts(model: model.metadata, runtime: Self.runtimeVersion) { throw IrodoriAssetFailure(code: "incompatible") }
        let layout = model.metadata.integers["speech.layout"]
        let fixedSteps = model.metadata.integers["irodori-tts.sampler.default_steps"]
        let pddSteps = layout == 6 && (fixedSteps == 2 || fixedSteps == 4) ? fixedSteps : nil
        let isV5 = layout == 4 || layout == 5 || pddSteps != nil
        let playbackSteps = pddSteps.map(Int64.init) ?? IrodoriConfiguration.playbackSteps(modelLayout: layout, v5Steps: configuration.v5Steps)
        var fields = [Self.runtimeVersion, model.hash, voiceHash, configuration.instructions, "steps=\(playbackSteps)", "seed=1", "wav24k16-v1", IrodoriTextChunker.policyVersion, IrodoriSentencePause.policyVersion]
        if pddSteps != nil { fields.append("decoder=" + IrodoriConfiguration.pddDecoder) }
        let signature = IrodoriNovelSpeechText.modelSignature(Self.digest(try JSONEncoder().encode(fields)), isV5: isV5)
        return Input(model: modelURL, modelSHA256: model.hash, voice: voiceURL, voiceSHA256: voiceHash, instructions: configuration.instructions, signature: signature, isV5: isV5, playbackSteps: playbackSteps, pdd: pddSteps != nil)
    }
    func signatureForReaderColors(voiceIdentifier: String, configuration: IrodoriConfiguration = .current) -> String? {
        try? resolve(voiceIdentifier: voiceIdentifier, configuration: configuration, cachedOnly: true,
                     includeBundledDefault: true, prepareVoiceForReader: true).signature
    }
    func signatureIfPrepared(voiceIdentifier: String? = nil, configuration: IrodoriConfiguration = .current) -> String? {
        try? resolve(voiceIdentifier: voiceIdentifier, configuration: configuration, cachedOnly: true).signature
    }
    func signature(voiceIdentifier: String? = nil, configuration: IrodoriConfiguration = .current) -> String {
        do { return try resolve(voiceIdentifier: voiceIdentifier, configuration: configuration).signature }
        catch {
            // Unavailable/deleted content cannot hit a previously valid voice's cache.
            let code = (error as? IrodoriAssetFailure)?.code ?? "corrupt"
            return Self.digest(Data("unavailable|\(voiceIdentifier ?? "irodori")|\(configuration.model)|\(configuration.reference)|\(configuration.instructions)|\(code)".utf8))
        }
    }
    func state(voiceIdentifier: String, configuration: IrodoriConfiguration = .current) -> State {
        do { _ = try resolve(voiceIdentifier: voiceIdentifier, configuration: configuration); return .ready }
        catch let failure as IrodoriAssetFailure { return State(rawValue: failure.code) ?? .corrupt }
        catch { return .corrupt }
    }
    func create(realm: Realm, displayName: String, voice: URL, originalPackage: URL? = nil, generationRecipe: IrodoriVoiceGenerationRecipe? = nil, assigningTo speakerID: String? = nil) throws -> String {
        let speaker = speakerID.flatMap { realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: $0) }
        if speakerID != nil, speaker == nil || speaker!.isDeleted { throw IrodoriAssetFailure(code: "missing") }
        let value = try file(voice, maximum: Self.maximumVoiceBytes, voice: true)
        var compatibility = try IrodoriVoiceCompatibility(metadata: value.metadata)
        if let generationRecipe {
            guard generationRecipe.isValid else { throw IrodoriAssetFailure(code: "format") }
            compatibility.generationRecipe = generationRecipe
        }
        let object = RealmIrodoriVoiceAsset(); object.id = UUID().uuidString.lowercased(); object.displayName = displayName
        object.contentSHA256 = value.hash
        object.compatibilityJSON = String(data: try JSONEncoder().encode(compatibility), encoding: .utf8)!
        let original = originalsDirectory.appendingPathComponent(object.id, isDirectory: true)
        var committed = false
        var originalCreated = false
        defer {
            if !committed {
                if let path = object.voiceFile?.filePath { try? FileManager.default.removeItem(at: path) }
                // Only this new copy is removed; caller's original package is untouched.
                if originalCreated { try? FileManager.default.removeItem(at: original) }
            }
        }
        if let originalPackage { try copyOriginal(originalPackage, destination: original); originalCreated = true }
        let expectedFile = CreamAsset.creamAssetDefaultURL().appendingPathComponent(object.recordID.recordName + "_voiceFile")
        guard !FileManager.default.fileExists(atPath: expectedFile.path) else { throw IrodoriAssetFailure(code: "immutable") }
        guard let asset = CreamAsset.create(object: object, propName: "voiceFile", url: voice, shouldOverwrite: false) else { throw IrodoriAssetFailure(code: "missing") }
        object.voiceFile = asset
        guard try Self.streamHash(asset.filePath, maximum: Self.maximumVoiceBytes) == value.hash else { throw IrodoriAssetFailure(code: "corrupt") }
        // No visible metadata until the complete, checked file exists. A crash before
        // commit may leave an unreferenced file, never a published partial record.
        try bindIdentity([Self.record(object)])
        try realm.write {
            realm.add(object)
            if let speaker { speaker.type = "IRODORI"; speaker.voiceIdentifier = object.id }
        }
        committed = true; refresh(realm: realm); return object.id
    }
    /// Use the ordinary new-speaker defaults, not an edited speaker's tuning.
    func createSpeaker(realm: Realm, assetID: String, displayName: String) throws -> String {
        mutationLock.lock(); defer { mutationLock.unlock() }
        realm.refresh()
        guard !(try deletedIDsUnlocked()).contains(assetID),
              let id = Self.canonicalID(assetID),
              let asset = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !asset.isDeleted else { throw IrodoriAssetFailure(code: "deleted") }
        guard let file = asset.voiceFile?.filePath, FileManager.default.fileExists(atPath: file.path) else { throw IrodoriAssetFailure(code: "missing") }
        try bindIdentity([Self.record(asset)])
        return try realm.write {
            guard let current = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !current.isDeleted else { throw IrodoriAssetFailure(code: "deleted") }
            let value = try RealmSpeakerSetting.create(realm: realm, displayName: displayName, inheritingDefaultRate:true)
            value.type = "IRODORI"; value.voiceIdentifier = id
            SpeakerAIProfile.fillEmptyFromSource(value,realm:realm)
            return value.name
        }
    }
    func assign(realm: Realm, speakerID: String, assetID: String) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        guard !(try deletedIDsUnlocked()).contains(assetID) else { throw IrodoriAssetFailure(code: "deleted") }
        guard let id = Self.canonicalID(assetID), let asset = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !asset.isDeleted,
              let speaker = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: speakerID), !speaker.isDeleted else { throw IrodoriAssetFailure(code: "missing") }
        try bindIdentity([Self.record(asset)])
        try realm.write { speaker.type = "IRODORI"; speaker.voiceIdentifier = id }
        refresh(realm: realm)
    }
    func rename(realm: Realm, id: String, displayName: String) throws {
        guard let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) else { throw IrodoriAssetFailure(code: "missing") }
        try realm.write { object.displayName = displayName; object.updatedDate = Date() }
        refresh(realm: realm)
    }
    // A device-local, reversible library removal. Do not set isDeleted: IceCream
    // deletes that CloudKit record and eventually removes the Realm object.
    private struct LibraryTrash: Codable { let version: Int; var ids: Set<String> }
    private var libraryTrashURL: URL { originalsDirectory.appendingPathExtension("library-trash.json") }
    private func readLibraryTrash() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: libraryTrashURL.path) else { return [] }
        guard try Self.stamp(libraryTrashURL).1 <= 8 * 1024 * 1024 else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_read_the_deleted_voice_list_Voice_data_has_been_kept", value: "Could not read the deleted voice list. Voice data has been kept.", comment: "Irodori and AI interface")) }
        let value = try JSONDecoder().decode(LibraryTrash.self, from: Data(contentsOf: libraryTrashURL))
        guard value.version == 1, value.ids.count <= 100000,
              value.ids.allSatisfy({ Self.canonicalID($0) == $0 }) else { throw IrodoriAssetFailure(code: "corrupt") }
        return value.ids
    }
    func libraryTrashIDs() throws -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return try readLibraryTrash()
    }
    func setLibraryTrashed(realm: Realm, id: String, trashed: Bool) throws {
        realm.refresh()
        guard Self.canonicalID(id) == id,
              let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !object.isDeleted else { throw IrodoriAssetFailure(code: "missing") }
        if trashed, !realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND voiceIdentifier = %@", id).isEmpty {
            throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_A_voice_used_by_speech_settings_cannot_be_deleted_First_select_anoth", value: "A voice used by speech settings cannot be deleted. First select another voice in those settings. Character and dialogue assignments will not change.", comment: "Irodori and AI interface"))
        }
        lock.lock(); defer { lock.unlock() }
        var ids = try readLibraryTrash()
        if trashed { ids.insert(id) } else { ids.remove(id) }
        let parent = libraryTrashURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try JSONEncoder().encode(LibraryTrash(version: 1, ids: ids)).write(to: libraryTrashURL, options: .atomic)
        var location = libraryTrashURL
        var flags = URLResourceValues(); flags.isExcludedFromBackup = true
        try? location.setResourceValues(flags)
    }
    func delete(realm: Realm, id: String) throws {
        guard let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) else { throw IrodoriAssetFailure(code: "missing") }
        try realm.write { object.isDeleted = true; object.updatedDate = Date() }
        // Preserve speaker/person assignments and all local original recordings.
        refresh(realm: realm)
    }
    func copyOriginal(_ source: URL, destination: URL) throws {
        let fm = FileManager.default; let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if parent.standardizedFileURL == originalsDirectory.standardizedFileURL {
            var local = parent; var values = URLResourceValues(); values.isExcludedFromBackup = true
            try local.setResourceValues(values)
        }
        let stage = parent.appendingPathComponent(".original-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false); defer { try? fm.removeItem(at: stage) }
        let verified = stage.appendingPathComponent("verify.wav")
        let manifest = try IrodoriReferenceAudioStore.materialize(package: source, destination: verified)
        try fm.removeItem(at: verified)
        // Copy only the verified fixed-name package members, not arbitrary neighbors.
        for name in ["manifest.json", manifest.storage.filename] {
            let input = try FileHandle(forReadingFrom: source.appendingPathComponent(name)); defer { try? input.close() }
            let target = stage.appendingPathComponent(name)
            guard fm.createFile(atPath: target.path, contents: nil) else { throw IrodoriAssetFailure(code: "missing") }
            let output = try FileHandle(forWritingTo: target); defer { try? output.close() }
            var copied: UInt64 = 0
            while true {
                let more = try autoreleasepool { () throws -> Bool in
                    try Task.checkCancellation()
                    guard let bytes = try input.read(upToCount: 65536), !bytes.isEmpty else { return false }
                    copied += UInt64(bytes.count)
                    guard copied <= 256 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
                    try output.write(contentsOf: bytes); return true
                }
                if !more { break }
            }
        }
        let check = stage.appendingPathComponent("check.wav")
        _ = try IrodoriReferenceAudioStore.materialize(package: stage, destination: check); try fm.removeItem(at: check)
        try Task.checkCancellation(); try fm.moveItem(at: stage, to: destination)
    }
    func copy(realm source: Realm, to destination: Realm, reconcileAfterPublish: Bool = true) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        let permanentlyDeleted = try deletedIDsUnlocked()
        var pending: [RealmIrodoriVoiceAsset] = []
        for object in source.objects(RealmIrodoriVoiceAsset.self) {
            let record = try Self.record(object)
            if let old = destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: record.id) {
                guard old.contentSHA256 == record.contentSHA256, try Self.record(old).compatibility == record.compatibility else { throw IrodoriAssetFailure(code: "immutable") }
                if old.updatedDate > object.updatedDate { continue }
            }
            let copied = RealmIrodoriVoiceAsset()
            copied.id = record.id; copied.displayName = record.displayName; copied.contentSHA256 = record.contentSHA256
            copied.compatibilityJSON = object.compatibilityJSON; copied.isDeleted = object.isDeleted; copied.updatedDate = object.updatedDate
            let old = destination.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: record.id)
            if old?.isDeleted == true || permanentlyDeleted.contains(record.id) { copied.isDeleted = true }
            let sourceURL = object.voiceFile?.filePath
            let retainedURL = old?.voiceFile?.filePath
            let localURL = [sourceURL, retainedURL].compactMap { $0 }.first { FileManager.default.isReadableFile(atPath: $0.path) }
            if let url = localURL, !copied.isDeleted {
                guard try Self.streamHash(url, maximum: Self.maximumVoiceBytes) == record.contentSHA256 else { throw IrodoriAssetFailure(code: "corrupt") }
                copied.voiceFile = CreamAsset.create(object: copied, propName: "voiceFile", url: url, shouldOverwrite: false)
                guard let stored = copied.voiceFile?.filePath,
                      try Self.streamHash(stored, maximum: Self.maximumVoiceBytes) == record.contentSHA256 else { throw IrodoriAssetFailure(code: "corrupt") }
            }
            pending.append(copied)
        }
        try Task.checkCancellation()
        try bindIdentity(pending.map { try Self.record($0) })
        try destination.write { destination.add(pending, update: .modified) }
        if reconcileAfterPublish { try reconcileDeletions(realm: destination) }
        refresh(realm: destination)
    }
}

extension IrodoriVoiceAssetStore {
    private struct Archive: Codable { let version: Int; let voices: [Record] }
    /// A standalone local archive. Original recordings are included only by explicit request;
    /// they are never properties of the CloudKit/Realm object.
    func exportArchive(realm: Realm, destination: URL, includeOriginals: Bool = false, onlyIDs: Set<String>? = nil) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        let removed = try deletedIDsUnlocked()
        let fm = FileManager.default
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".voices-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stage) }
        var records: [Record] = []
        for object in realm.objects(RealmIrodoriVoiceAsset.self) where onlyIDs?.contains(object.id) ?? true {
            try Task.checkCancellation()
            let record = try Self.record(object); try bindIdentity([record]); records.append(record)
            if !removed.contains(record.id), let url = object.voiceFile?.filePath, fm.isReadableFile(atPath: url.path) {
                let checked = try file(url, maximum: Self.maximumVoiceBytes, voice: true)
                guard checked.hash == record.contentSHA256, try IrodoriVoiceCompatibility(metadata: checked.metadata) == record.compatibility else { throw IrodoriAssetFailure(code: "corrupt") }
                let copied = stage.appendingPathComponent(record.id + ".voice.gguf")
                try fm.copyItem(at: url, to: copied)
                guard try Self.streamHash(copied, maximum: Self.maximumVoiceBytes) == record.contentSHA256 else { throw IrodoriAssetFailure(code: "corrupt") }
            }
            let original = originalsDirectory.appendingPathComponent(record.id)
            if includeOriginals, !removed.contains(record.id), fm.fileExists(atPath: original.path) {
                try copyOriginal(original, destination: stage.appendingPathComponent(record.id + ".original"))
            }
        }
        try JSONEncoder().encode(Archive(version: 1, voices: records)).write(to: stage.appendingPathComponent("manifest.json"), options: .atomic)
        try Task.checkCancellation(); try fm.moveItem(at: stage, to: destination)
    }
    func restoreArchive(realm: Realm, source: URL, includeOriginals: Bool = false, reconcileAfterPublish: Bool = true) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        let fm = FileManager.default
        let manifestURL = source.appendingPathComponent("manifest.json")
        guard try Self.stamp(manifestURL).1 <= 8 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: manifestURL))
        guard archive.version == 1, archive.voices.count <= 10000,
              Set(archive.voices.map(\.id)).count == archive.voices.count else { throw IrodoriAssetFailure(code: "format") }
        let staging = try Realm(configuration: Realm.Configuration(inMemoryIdentifier: UUID().uuidString,
                            objectTypes: [RealmIrodoriVoiceAsset.self, CreamAsset.self]))
        var created: [URL] = []; var completed = false
        defer { if !completed { for url in created { try? fm.removeItem(at: url) } } }
        // Validate all immutable metadata and files before publishing any Realm rows.
        for record in archive.voices {
            guard Self.canonicalID(record.id) == record.id, Self.validRecordHash(record.contentSHA256), record.compatibility.isValid else { throw IrodoriAssetFailure(code: "corrupt") }
            if let old = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: record.id) {
                let oldRecord = try Self.record(old)
                guard oldRecord.contentSHA256 == record.contentSHA256, oldRecord.compatibility == record.compatibility else { throw IrodoriAssetFailure(code: "immutable") }
            }
            let object = RealmIrodoriVoiceAsset(); object.id = record.id; object.displayName = record.displayName
            object.contentSHA256 = record.contentSHA256; object.compatibilityJSON = String(data: try JSONEncoder().encode(record.compatibility), encoding: .utf8)!
            object.isDeleted = record.isDeleted; object.updatedDate = record.updatedDate
            let voice = source.appendingPathComponent(record.id + ".voice.gguf")
            if !record.isDeleted, !(try deletedVoiceIDs()).contains(record.id), fm.fileExists(atPath: voice.path) {
                let checked = try file(voice, maximum: Self.maximumVoiceBytes, voice: true)
                guard checked.hash == record.contentSHA256, try IrodoriVoiceCompatibility(metadata: checked.metadata) == record.compatibility else { throw IrodoriAssetFailure(code: "corrupt") }
                let target = CreamAsset.creamAssetDefaultURL().appendingPathComponent(object.recordID.recordName + "_voiceFile")
                let existed = fm.fileExists(atPath: target.path)
                if existed, try Self.streamHash(target, maximum: Self.maximumVoiceBytes) != record.contentSHA256 { throw IrodoriAssetFailure(code: "immutable") }
                guard let asset = CreamAsset.create(object: object, propName: "voiceFile", url: voice, shouldOverwrite: false) else { throw IrodoriAssetFailure(code: "missing") }
                if !existed { created.append(asset.filePath) }
                guard try Self.streamHash(asset.filePath, maximum: Self.maximumVoiceBytes) == record.contentSHA256 else { throw IrodoriAssetFailure(code: "corrupt") }
                object.voiceFile = asset
            }
            let original = source.appendingPathComponent(record.id + ".original")
            let local = originalsDirectory.appendingPathComponent(record.id)
            if includeOriginals, !record.isDeleted, !(try deletedVoiceIDs()).contains(record.id), fm.fileExists(atPath: original.path), !fm.fileExists(atPath: local.path) {
                try copyOriginal(original, destination: local); created.append(local)
            }
            try staging.write { staging.add(object) }
        }
        try copy(realm: staging, to: realm, reconcileAfterPublish: reconcileAfterPublish)
        completed = true
    }
}

extension IrodoriVoiceAssetStore {
    struct BackupWarning: Codable, Equatable {
        let assetID: String
        let code: String
    }
    struct BackupResult {
        let warnings: [BackupWarning]
        let restoredCount: Int
        static let empty = BackupResult(warnings: [], restoredCount: 0)
        var message: String {
            let counts = Dictionary(grouping: warnings, by: \.code)
            let labels = ["original_corrupt":NSLocalizedString("IrodoriL10n_Voices_whose_local_source_audio_cannot_be_verified", value: "Voices whose local source audio cannot be verified", comment: "Irodori and AI interface"), "missing":NSLocalizedString("IrodoriL10n_Voices_whose_files_have_not_been_downloaded", value: "Voices whose files have not been downloaded", comment: "Irodori and AI interface"), "deleted":NSLocalizedString("IrodoriL10n_Deleted_voices", value: "Deleted voices", comment: "Irodori and AI interface"), "corrupt":NSLocalizedString("IrodoriL10n_Corrupt_voices", value: "Corrupt voices", comment: "Irodori and AI interface"), "incompatible":NSLocalizedString("IrodoriL10n_Voices_incompatible_with_the_current_model", value: "Voices incompatible with the current model", comment: "Irodori and AI interface"), "model":NSLocalizedString("IrodoriL10n_Voices_without_a_configured_main_model", value: "Voices without a configured main model", comment: "Irodori and AI interface"), "immutable":NSLocalizedString("IrodoriL10n_Backups_conflicting_with_different_content_under_the_same_voice_ID", value: "Backups conflicting with different content under the same voice ID", comment: "Irodori and AI interface"), "archive_invalid":NSLocalizedString("IrodoriL10n_Backups_whose_voice_assets_could_not_be_restored", value: "Backups whose voice assets could not be restored", comment: "Irodori and AI interface")]
            return counts.keys.sorted().map { String(format: NSLocalizedString("IrodoriL10n_Text_b0a0e4", value: "%@: %@", comment: "Irodori and AI interface"), String(describing: labels[$0] ?? $0), String(describing: counts[$0]!.count)) }.joined(separator: "\n")
        }
    }
    static let backupKey = "irodori_voice_assets"
    static let backupFolder = "irodori_voices"
    func exportBackup(realm: Realm, directory: URL, includeOriginals: Bool) throws -> [String: Any] {
        try exportArchive(realm: realm, destination: directory.appendingPathComponent(Self.backupFolder), includeOriginals: includeOriginals)
        return ["version": 1, "folder": Self.backupFolder, "includes_originals": includeOriginals]
    }
    func restoreBackup(realm: Realm, dictionary: NSDictionary, directory: URL?, configuration: IrodoriConfiguration = .current) throws -> BackupResult {
        guard let payload = dictionary[Self.backupKey] else { return .empty }
        guard let info = payload as? [String: Any], (info["version"] as? Int) == 1,
              info["folder"] as? String == Self.backupFolder,
              let originals = info["includes_originals"] as? Bool, let directory else { throw IrodoriAssetFailure(code: "format") }
        let source = directory.appendingPathComponent(Self.backupFolder)
        let manifest = source.appendingPathComponent("manifest.json")
        guard try Self.stamp(manifest).1 <= 8 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
        let archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: manifest))
        try restoreArchive(realm: realm, source: source, includeOriginals: originals)
        var warnings: [BackupWarning] = []
        for voice in archive.voices {
            let state = state(voiceIdentifier: voice.id, configuration: configuration)
            if state != .ready { warnings.append(BackupWarning(assetID: voice.id, code: state.rawValue)) }
            let original = originalsDirectory.appendingPathComponent(voice.id)
            if FileManager.default.fileExists(atPath: original.path) {
                let check = FileManager.default.temporaryDirectory.appendingPathComponent("voice-original-check-" + UUID().uuidString + ".wav")
                defer { try? FileManager.default.removeItem(at: check) }
                do { _ = try IrodoriReferenceAudioStore.materialize(package: original, destination: check) }
                catch is CancellationError { throw CancellationError() }
                catch { warnings.append(BackupWarning(assetID: voice.id, code: "original_corrupt")) }
            }
        }
        return BackupResult(warnings: warnings, restoredCount: archive.voices.count)
    }
}

extension IrodoriVoiceAssetStore {
    private var deletionURL: URL { originalsDirectory.appendingPathExtension("deleted-voices.json") }
    private func deletedIDsUnlocked() throws -> Set<String> {
        if let deletionIDsCache { return deletionIDsCache }
        guard FileManager.default.fileExists(atPath: deletionURL.path) else { deletionIDsCache = []; return [] }
        guard try Self.stamp(deletionURL).1 <= 8 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "corrupt") }
        let ids = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: deletionURL))
        guard ids.allSatisfy({ Self.canonicalID($0) == $0 }) else { throw IrodoriAssetFailure(code: "corrupt") }
        deletionIDsCache = ids
        return ids
    }
    func deletedVoiceIDs() throws -> Set<String> {
        mutationLock.lock(); defer { mutationLock.unlock() }
        return try deletedIDsUnlocked()
    }
    private func rememberDeletion(_ id: String) throws {
        var ids = try deletedIDsUnlocked(); ids.insert(id)
        try FileManager.default.createDirectory(at: deletionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ids).write(to: deletionURL, options: .atomic)
        deletionIDsCache = ids
        IrodoriVoiceIdentity.invalidatePlanningSignatures()
    }
    final class UseLease {
        private var release: (() -> Void)?
        init(_ release: @escaping () -> Void) { self.release = release }
        deinit { release?() }
    }
    func isVoiceInUse(_ id: String) -> Bool {
        mutationLock.lock(); defer { mutationLock.unlock() }
        return voiceUsers[id, default: 0] > 0
    }
    func beginUse(_ identifier: String?) throws -> UseLease? {
        guard let identifier, let id = Self.canonicalID(identifier) else { return nil }
        mutationLock.lock(); defer { mutationLock.unlock() }
        guard !(try deletedIDsUnlocked()).contains(id) else { throw IrodoriAssetFailure(code: "deleted") }
        voiceUsers[id, default: 0] += 1
        return UseLease { [self] in
            mutationLock.lock(); voiceUsers[id, default: 1] -= 1
            if voiceUsers[id] == 0 { voiceUsers.removeValue(forKey: id) }
            let pending = cleanupConfigurations[id]
            mutationLock.unlock()
            if let configuration = pending, let realm = try? Realm(configuration: configuration) { try? reconcileDeletions(realm: realm) }
        }
    }
    /// Refuse ambiguous ownership instead of deleting a shared or arbitrary path.
    private func deletionPaths(realm: Realm, id: String) throws -> [URL] {
        let fm = FileManager.default
        let expected = CreamAsset.creamAssetDefaultURL().appendingPathComponent(id + "_voiceFile")
        if let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), let actual = object.voiceFile?.filePath,
           actual.standardizedFileURL != expected.standardizedFileURL { throw IrodoriAssetFailure(code: "corrupt") }
        guard !realm.objects(RealmIrodoriVoiceAsset.self).contains(where: { $0.id != id && $0.voiceFile?.filePath.standardizedFileURL == expected.standardizedFileURL }) else {
            throw IrodoriFailure(message: NSLocalizedString("IrodoriDelete_Shared", comment: ""))
        }
        let original = originalsDirectory.appendingPathComponent(id, isDirectory: true)
        for path in [expected, original] where fm.fileExists(atPath: path.path) {
            let expectedParent = path.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(path.lastPathComponent).standardizedFileURL
            guard path.resolvingSymlinksInPath().standardizedFileURL == expectedParent else { throw IrodoriAssetFailure(code: "corrupt") }
            if path == original {
                guard let enumerator = fm.enumerator(at: path, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { throw IrodoriAssetFailure(code: "corrupt") }
                for case let child as URL in enumerator {
                    guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw IrodoriAssetFailure(code: "corrupt") }
                }
            }
        }
        let sharing = sharingURL(id)
        if fm.fileExists(atPath: sharing.path), sharing.resolvingSymlinksInPath().standardizedFileURL != sharing.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(sharing.lastPathComponent).standardizedFileURL { throw IrodoriAssetFailure(code: "corrupt") }
        return [expected, original, sharing]
    }
    func permanentlyDelete(realm: Realm, id: String) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        realm.refresh()
        guard Self.canonicalID(id) == id else { throw IrodoriAssetFailure(code: "missing") }
        if realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) == nil {
            guard try deletedIDsUnlocked().contains(id) else { throw IrodoriAssetFailure(code: "missing") }
            try reconcileDeletions(realm: realm); return
        }
        guard realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND voiceIdentifier = %@", id).isEmpty,
              voiceUsers[id, default: 0] == 0 else { throw IrodoriFailure(message: NSLocalizedString("IrodoriDelete_InUse", comment: "")) }
        _ = try deletionPaths(realm: realm, id: id)
        try rememberDeletion(id) // durable intent first: failures below are retryable, never resurrect.
        try reconcileDeletions(realm: realm)
    }
    func receiveRemoteDeletion(realm: Realm, id: String) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        guard Self.canonicalID(id) == id else { throw IrodoriAssetFailure(code: "corrupt") }
        try rememberDeletion(id)
        try reconcileDeletions(realm: realm, only: id)
    }
    func reconcileDeletions(realm: Realm, only target: String? = nil) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        let ids = try deletedIDsUnlocked()
        for id in ids where target == nil || target == id {
            cleanupConfigurations[id] = realm.configuration
            if let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !object.isDeleted {
                try realm.write { object.isDeleted = true; object.updatedDate = Date() }
            }
            guard voiceUsers[id, default: 0] == 0 else { continue }
            let removedPaths = try deletionPaths(realm: realm, id: id)
            for url in removedPaths where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            if let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) {
                try realm.write {
                    if let asset = object.voiceFile { realm.delete(asset) }
                    realm.delete(object)
                }
            }
            // The UUID deletion set is sufficient to reject old sync/backup payloads.
            // Remove redundant immutable metadata after the files and Realm row are gone.
            try bindIdentity([])
            lock.lock()
            var next = identities ?? [:]
            if next.removeValue(forKey: id) != nil {
                do {
                    try JSONEncoder().encode(IdentityLedger(version: 1, identities: next)).write(to: identityURL, options: .atomic)
                    identities = next
                } catch { lock.unlock(); throw error }
            }
            snapshots.removeValue(forKey: id)
            for path in removedPaths { files.removeValue(forKey: path.path) }
            lock.unlock()
            cleanupConfigurations.removeValue(forKey: id)
        }
    }
    /// Serialized with deletion and leases; CKAsset payload is copied only after the tombstone check.
    func receiveCloudVoice(realm: Realm, record: CKRecord) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        realm.refresh()
        let id = record["id"] as? String ?? record.recordID.recordName
        guard Self.canonicalID(id) == id, id == record.recordID.recordName else { throw IrodoriAssetFailure(code: "corrupt") }
        if (try deletedIDsUnlocked()).contains(id) { try reconcileDeletions(realm: realm, only: id); return }
        let object = RealmIrodoriVoiceAsset(); object.id = id
        object.displayName = record["displayName"] as? String ?? ""
        object.contentSHA256 = record["contentSHA256"] as? String ?? ""
        object.compatibilityJSON = record["compatibilityJSON"] as? String ?? ""
        object.updatedDate = record["updatedDate"] as? Date ?? Date.distantPast
        object.isDeleted = (record["isDeleted"] as? NSNumber)?.boolValue ?? false
        let checked = try Self.record(object)
        func verifiedPayload(at url: URL) throws -> FileRecord {
            let payload = try file(url, maximum: Self.maximumVoiceBytes, voice: true)
            guard payload.hash == checked.contentSHA256,
                  try IrodoriVoiceCompatibility(metadata: payload.metadata) == checked.compatibility else {
                throw IrodoriAssetFailure(code: "corrupt")
            }
            return payload
        }
        if let old = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) {
            let existing = try Self.record(old)
            guard existing.contentSHA256 == checked.contentSHA256, existing.compatibility == checked.compatibility else { throw IrodoriAssetFailure(code: "immutable") }
            if old.isDeleted { try rememberDeletion(id); try reconcileDeletions(realm: realm, only: id); return }
            // An old record's soft-delete marker must not beat newer local
            // metadata. A CloudKit record deletion is handled separately.
            if object.isDeleted && old.updatedDate > object.updatedDate { return }
            if !object.isDeleted, let asset = old.voiceFile, (try? verifiedPayload(at: asset.filePath)) != nil {
                try bindIdentity([checked])
                if old.updatedDate > object.updatedDate ||
                   (old.updatedDate == object.updatedDate && old.displayName == object.displayName) { return }
                object.voiceFile = asset // Preserve already-verified immutable bytes.
            } else if !object.isDeleted, old.updatedDate > object.updatedDate {
                // Repair old immutable bytes without overwriting more recent metadata.
                object.displayName = old.displayName
                object.updatedDate = old.updatedDate
            }
        }
        if object.isDeleted { try rememberDeletion(id) }
        else if object.voiceFile == nil {
            guard let asset = record["voiceFile"] as? CKAsset, let url = asset.fileURL else { throw IrodoriAssetFailure(code: "missing") }
            _ = try verifiedPayload(at: url)
            try bindIdentity([checked])
            guard let installed = CreamAsset.installValidatedReceivedAsset(object: object, propName: "voiceFile", from: url) else {
                throw IrodoriAssetFailure(code: "missing")
            }
            _ = try verifiedPayload(at: installed.filePath)
            object.voiceFile = installed
        }
        try realm.write { realm.add(object, update: .modified) }
        if object.isDeleted { try reconcileDeletions(realm: realm, only: id) }
        refresh(realm: realm)
    }
}

extension IrodoriVoiceAssetStore {
    struct SharedVoice: Identifiable, Sendable {
        let id = UUID()
        let directory: URL
        let archive: URL
        let includesOriginal: Bool
    }
    private struct SharingInformation: Codable {
        let format: String
        let source: String?
        let usageTerms: String?
        let consent: String?
        let rightsStatus: String
        static let unknown = SharingInformation(format: "irodori-voice-share/1", source: nil, usageTerms: nil, consent: nil, rightsStatus: "not-recorded")
        var valid: Bool { format == "irodori-voice-share/1" && [source, usageTerms, consent].allSatisfy { ($0?.count ?? 0) <= 4096 } && rightsStatus.count <= 128 }
    }
    private var sharingDirectory: URL { originalsDirectory.appendingPathExtension("sharing") }
    private func sharingURL(_ id: String) -> URL { sharingDirectory.appendingPathComponent(id + ".json") }
    func hasOriginal(voiceID: String) -> Bool {
        guard Self.canonicalID(voiceID) == voiceID else { return false }
        return FileManager.default.isReadableFile(atPath: originalsDirectory.appendingPathComponent(voiceID).appendingPathComponent("manifest.json").path)
    }
    private func sharingInfo(_ id: String) throws -> SharingInformation {
        let url = sharingURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return .unknown }
        guard try Self.stamp(url).1 <= 65536 else { throw IrodoriAssetFailure(code: "corrupt") }
        let value = try JSONDecoder().decode(SharingInformation.self, from: Data(contentsOf: url))
        guard value.valid else { throw IrodoriAssetFailure(code: "corrupt") }
        return value
    }
    static func sharedArchiveFilename(displayName: String, voiceID: String) -> String {
        // Only an explicit display name, never the original recording's filename or path.
        let normalized = displayName.precomposedStringWithCanonicalMapping
        var value = ""; var separator = false
        for character in normalized {
            let allowed = character.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
            } || character == "-" || character == "_"
            if allowed {
                let addition = (separator && !value.isEmpty ? "-" : "") + String(character)
                if value.utf8.count + addition.utf8.count > 80 { break }
                value += addition; separator = false
            } else { separator = true }
        }
        if value.isEmpty { value = "Voice" }
        return "IrodoriVoice-" + value + "-" + voiceID + "." + Self.archiveExtension
    }
    func exportVoice(realm: Realm, voiceID: String, includeOriginal: Bool) throws -> SharedVoice {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        mutationLock.lock(); defer { mutationLock.unlock() }
        let lease = try beginUse(voiceID); defer { withExtendedLifetime(lease) {} }
        realm.refresh()
        guard Self.canonicalID(voiceID) == voiceID, let object = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: voiceID), !object.isDeleted,
              let url = object.voiceFile?.filePath, FileManager.default.isReadableFile(atPath: url.path) else { throw IrodoriAssetFailure(code: "missing") }
        if includeOriginal, !hasOriginal(voiceID: voiceID) { throw IrodoriFailure(message: NSLocalizedString("IrodoriShare_OriginalMissing", comment: "")) }
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("IrodoriVoiceShare-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        var complete = false; defer { if !complete { try? fm.removeItem(at: parent) } }
        let payload = parent.appendingPathComponent("payload")
        try exportArchive(realm: realm, destination: payload, includeOriginals: false, onlyIDs: [voiceID])
        if includeOriginal {
            // A regular WAV can be reused by the catalog UI without private package tooling.
            let original = originalsDirectory.appendingPathComponent(voiceID)
            _ = try IrodoriReferenceAudioStore.materialize(package: original, destination: payload.appendingPathComponent(voiceID + ".reference.wav"))
        }
        let manifestURL = payload.appendingPathComponent("manifest.json")
        guard var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any] else { throw IrodoriAssetFailure(code: "format") }
        manifest["format"] = "irodori-voice-share/1"
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL, options: .atomic)
        try JSONEncoder().encode(sharingInfo(voiceID)).write(to: payload.appendingPathComponent("sharing-info.json"), options: .atomic)
        let archive = parent.appendingPathComponent(Self.sharedArchiveFilename(displayName: object.displayName, voiceID: voiceID))
        try Task.checkCancellation()
        guard SSZipArchive.createZipFile(atPath: archive.path, withContentsOfDirectory: payload.path, keepParentDirectory: false, compressionLevel: 6, password: nil, aes: false, progressHandler: nil) else { throw IrodoriAssetFailure(code: "format") }
        try Task.checkCancellation()
        _ = try Self.validateSharedZip(archive)
        try fm.removeItem(at: payload)
        complete = true
        return SharedVoice(directory: parent, archive: archive, includesOriginal: includeOriginal)
    }
    struct SharingSummary: Identifiable, Sendable, Equatable {
        let id: String
        let source: String?
        let terms: String?
        let consent: String?
        let rightsStatus: String
        let hasOriginal: Bool
    }
    func sharingSummary(_ id: String) throws -> SharingSummary {
        mutationLock.lock(); defer { mutationLock.unlock() }
        guard Self.canonicalID(id) == id else { throw IrodoriAssetFailure(code: "format") }
        let info = try sharingInfo(id)
        return .init(id: id, source: info.source, terms: info.usageTerms, consent: info.consent, rightsStatus: info.rightsStatus, hasOriginal: hasOriginal(voiceID: id))
    }
    struct DuplicateMember: Identifiable, Sendable {
        let id: String
        let name: String
        let speakerCount: Int
        let inUse: Bool
        let sharing: SharingSummary
        let originalMetadataSHA256: String?
    }
    struct DuplicateGroup: Identifiable, Sendable {
        let id: String
        let bytes: UInt64
        let hash: String
        let members: [DuplicateMember]
    }
    struct DuplicateScan: Sendable {
        let groups: [DuplicateGroup]
        let unavailable: [String]
    }
    // Explicit scans always read the actual bytes; normal list rendering never calls this.
    private func duplicateIdentity(realm: Realm, id: String) throws -> (String, UInt64, String) {
        mutationLock.lock()
        let deleted: Bool
        do { deleted = try deletedIDsUnlocked().contains(id); mutationLock.unlock() }
        catch { mutationLock.unlock(); throw error }
        guard Self.canonicalID(id) == id, !deleted,
              let row = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !row.isDeleted,
              let url = row.voiceFile?.filePath else { throw IrodoriAssetFailure(code: "missing") }
        let before = try Self.stamp(url)
        guard before.1 > 0, before.1 <= Self.maximumVoiceBytes,
              try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw IrodoriAssetFailure(code: "corrupt") }
        let hash = try Self.streamHash(url, maximum: Self.maximumVoiceBytes)
        let actual = try IrodoriVoiceCompatibility(metadata: IrodoriGGUF.read(url, voice: true))
        let declared = try JSONDecoder().decode(IrodoriVoiceCompatibility.self, from: Data(row.compatibilityJSON.utf8))
        guard actual == declared, hash == row.contentSHA256, before.0 == (try Self.stamp(url)).0 else { throw IrodoriAssetFailure(code: "corrupt") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let identity = hash + ":" + String(before.1) + ":" + Self.digest(try encoder.encode(actual))
        return (identity, before.1, hash)
    }
    func scanDuplicates(realm: Realm, progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> DuplicateScan {
        // Native use must not wait behind a whole-library hash scan. Per-asset
        // leases prevent deletion while hashing, without holding the mutation lock.
        realm.refresh()
        let ids = realm.objects(RealmIrodoriVoiceAsset.self).filter("isDeleted = false").map(\.id).sorted()
        var grouped: [String: [DuplicateMember]] = [:], sizes: [String: (UInt64, String)] = [:], unavailable: [String] = []
        for (index, id) in ids.enumerated() {
            try Task.checkCancellation()
            do {
                let wasInUse = isVoiceInUse(id)
                let lease = try beginUse(id); defer { withExtendedLifetime(lease) {} }
                let value = try duplicateIdentity(realm: realm, id: id)
                guard let row = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) else { throw IrodoriAssetFailure(code: "missing") }
                let originalHash = try duplicateOriginalMetadata(id)
                let member = DuplicateMember(id: id, name: row.displayName,
                    speakerCount: realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND voiceIdentifier = %@", id).count,
                    inUse: wasInUse, sharing: try sharingSummary(id), originalMetadataSHA256: originalHash)
                grouped[value.0, default: []].append(member); sizes[value.0] = (value.1, value.2)
            } catch is CancellationError { throw CancellationError() }
            catch { unavailable.append(realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id)?.displayName ?? id) }
            progress(index + 1, ids.count)
        }
        try Task.checkCancellation()
        return DuplicateScan(groups: grouped.keys.sorted().compactMap { key in
            guard let members = grouped[key], members.count > 1, let value = sizes[key] else { return nil }
            return DuplicateGroup(id: key, bytes: value.0, hash: value.1, members: members.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }, unavailable: unavailable)
    }
    // A scan result is not authority to delete: re-read both live assets under the
    // same lock as native leases and deletion. Never reassign speaker references.
    private func duplicateOriginalMetadata(_ id: String) throws -> String? {
        let manifest = originalsDirectory.appendingPathComponent(id).appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifest.path) ? try Self.streamHash(manifest, maximum: 65536) : nil
    }
    func deleteDuplicate(realm: Realm, id: String, keeping: String, expectedGroup: DuplicateGroup) throws {
        mutationLock.lock(); defer { mutationLock.unlock() }
        realm.refresh()
        guard id != keeping else { throw IrodoriAssetFailure(code: "format") }
        let target = try duplicateIdentity(realm: realm, id: id)
        let keeper = try duplicateIdentity(realm: realm, id: keeping)
        guard target.0 == keeper.0, target.0 == expectedGroup.id else { throw IrodoriAssetFailure(code: "immutable") }
        // The confirmation described these specific conditions. If sync/import or
        // a rename changed either entry since scanning, require a fresh review.
        for candidate in [id, keeping] {
            guard let expected = expectedGroup.members.first(where: { $0.id == candidate }),
                  realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: candidate)?.displayName == expected.name,
                  try sharingSummary(candidate) == expected.sharing,
                  try duplicateOriginalMetadata(candidate) == expected.originalMetadataSHA256 else { throw IrodoriAssetFailure(code: "immutable") }
        }
        try Task.checkCancellation()
        try permanentlyDelete(realm: realm, id: id)
    }
    static let maximumSharedVoices = 100
    func exportVoices(realm: Realm, voiceIDs: [String], includeOriginals: Bool,
                      progress: @Sendable (Int, Int) -> Void = { _,_ in }) throws -> SharedVoice {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        mutationLock.lock(); defer { mutationLock.unlock() }
        guard !voiceIDs.isEmpty, voiceIDs.count <= Self.maximumSharedVoices, Set(voiceIDs).count == voiceIDs.count else { throw IrodoriAssetFailure(code: "format") }
        realm.refresh()
        let leases = try voiceIDs.map { try beginUse($0) }; defer { withExtendedLifetime(leases) {} }
        for id in voiceIDs {
            guard Self.canonicalID(id) == id, let row = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !row.isDeleted, !row.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, row.displayName.utf8.count <= 4096,
                  let file = row.voiceFile?.filePath, FileManager.default.isReadableFile(atPath: file.path) else { throw IrodoriAssetFailure(code: "missing") }
        }
        let fm = FileManager.default, parent = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriVoiceShare-" + UUID().uuidString)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        var completed = false; defer { if !completed { try? fm.removeItem(at: parent) } }
        let payload = parent.appendingPathComponent("payload")
        try exportArchive(realm: realm, destination: payload, onlyIDs: Set(voiceIDs))
        for (index, id) in voiceIDs.enumerated() {
            try Task.checkCancellation()
            try JSONEncoder().encode(sharingInfo(id)).write(to: payload.appendingPathComponent(id + ".sharing.json"), options: .atomic)
            if includeOriginals, hasOriginal(voiceID: id) {
                _ = try IrodoriReferenceAudioStore.materialize(package: originalsDirectory.appendingPathComponent(id), destination: payload.appendingPathComponent(id + ".reference.wav"))
            }
            progress(index + 1, voiceIDs.count * 2)
        }
        let manifestURL = payload.appendingPathComponent("manifest.json")
        guard var manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any] else { throw IrodoriAssetFailure(code: "format") }
        manifest["format"] = "irodori-voice-bundle/1"
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]).write(to: manifestURL, options: .atomic)
        let archive = parent.appendingPathComponent("IrodoriVoices-" + String(voiceIDs.count) + "-" + UUID().uuidString.lowercased() + "." + Self.archiveExtension)
        let files = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: [.fileSizeKey]).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var bytes: UInt64 = 0
        for file in files { bytes += try Self.stamp(file).1; guard bytes <= 1024 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") } }
        let zip = SSZipArchive(path: archive.path)
        guard zip.open() else { throw IrodoriAssetFailure(code: "format") }
        var closed = false; defer { if !closed { _ = zip.close() } }
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            guard zip.writeFile(atPath: file.path, withFileName: file.lastPathComponent, withPassword: nil) else { throw IrodoriAssetFailure(code: "format") }
            progress(voiceIDs.count + (index + 1) * voiceIDs.count / files.count, voiceIDs.count * 2)
        }
        guard zip.close() else { throw IrodoriAssetFailure(code: "format") }; closed = true
        try Task.checkCancellation(); _ = try Self.validateSharedZip(archive)
        try fm.removeItem(at: payload); completed = true
        return SharedVoice(directory: parent, archive: archive, includesOriginal: includeOriginals)
    }
    /// Bounded ZIP central + local header validation precedes any extraction.
    /// Only our voice package names, regular files and the original directory are allowed.
    private static func validateSharedZip(_ source: URL, extractingTo destination: URL? = nil) throws -> Set<String> {
        func invalidZip(line: Int = #line) -> IrodoriAssetFailure {
            #if DEBUG
            print("[IrodoriFlow] voice_archive.reject stageLine=\(line)")
            #endif
            return IrodoriAssetFailure(code: "format")
        }
        let file = try FileHandle(forReadingFrom: source); defer { try? file.close() }
        let length = try file.seekToEnd()
        guard length >= 22, length <= 512 * 1024 * 1024 else { throw invalidZip() }
        func read(_ offset: UInt64, _ count: Int) throws -> Data {
            guard count >= 0, count <= 1024 * 1024, offset <= length, UInt64(count) <= length - offset else { throw invalidZip() }
            try file.seek(toOffset: offset)
            guard let data = try file.read(upToCount: count), data.count == count else { throw invalidZip() }; return data
        }
        func extract(name: String, method: UInt64, start: UInt64, compressed: UInt64, bytes: UInt64, crc: UInt64) throws {
            guard let destination else { return }
            let target = destination.appendingPathComponent(name)
            if name.hasSuffix("/") {
                guard compressed == 0, bytes == 0 else { throw invalidZip() }
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true); return
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw invalidZip() }
            let output = try FileHandle(forWritingTo: target); defer { try? output.close() }
            var produced: UInt64 = 0; var checksum = crc32(0, nil, 0)
            func write(_ data: Data) throws {
                guard UInt64(data.count) <= bytes - produced else { throw invalidZip() }
                produced += UInt64(data.count)
                checksum = data.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }
                try output.write(contentsOf: data)
            }
            var stream = z_stream(); var ended = false
            if method == 8 {
                guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw invalidZip() }
            }
            defer { if method == 8 { inflateEnd(&stream) } }
            var offset = start; var remaining = compressed
            while remaining > 0 {
                try Task.checkCancellation()
                let input = try read(offset, Int(min(remaining, 65536)))
                remaining -= UInt64(input.count); offset += UInt64(input.count)
                if method == 0 { try write(input); continue }
                guard !ended else { throw invalidZip() }
                try input.withUnsafeBytes { raw in
                    stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(input.count)
                    repeat {
                        try Task.checkCancellation()
                        var buffer = [UInt8](repeating: 0, count: 65536)
                        let result = buffer.withUnsafeMutableBytes { raw -> Int32 in
                            stream.next_out = raw.bindMemory(to: Bytef.self).baseAddress; stream.avail_out = uInt(raw.count)
                            return inflate(&stream, Z_NO_FLUSH)
                        }
                        let used = buffer.count - Int(stream.avail_out)
                        if result == Z_BUF_ERROR, used == 0, stream.avail_in == 0 { break }
                        guard result == Z_OK || result == Z_STREAM_END else { throw invalidZip() }
                        try write(Data(buffer.prefix(used)))
                        if result == Z_STREAM_END {
                            ended = true
                            guard stream.avail_in == 0, remaining == 0 else { throw invalidZip() }
                            break
                        }
                        guard used > 0 || stream.avail_in == 0 else { throw invalidZip() }
                    } while stream.avail_in > 0 || stream.avail_out == 0
                }
            }
            guard (method == 0 || ended), produced == bytes, UInt64(checksum) == crc else { throw invalidZip() }
        }
        func n(_ data: Data, _ offset: Int, _ bytes: Int) -> UInt64 {
            (0..<bytes).reduce(0) { $0 | UInt64(data[offset + $1]) << (8 * $1) }
        }
        let tailStart = length - min(length, 65557), tail = try read(tailStart, Int(length - tailStart))
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { n(tail,$0,4) == 0x06054b50 && $0 + 22 + Int(n(tail,$0+20,2)) == tail.count }),
              n(tail,end+4,2) == 0, n(tail,end+6,2) == 0, n(tail,end+8,2) == n(tail,end+10,2) else { throw invalidZip() }
        let count = Int(n(tail,end+10,2)), size = n(tail,end+12,4), offset = n(tail,end+16,4)
        guard (2...1000).contains(count), size <= 1024 * 1024, offset + size == tailStart + UInt64(end) else { throw invalidZip() }
        let central = try read(offset, Int(size)); var position = 0; var names = Set<String>(); var total: UInt64 = 0
        for _ in 0..<count {
            try Task.checkCancellation()
            guard position + 46 <= central.count, n(central,position,4) == 0x02014b50 else { throw invalidZip() }
            let flags = n(central,position+8,2), method = n(central,position+10,2)
            var compressed = n(central,position+20,4), bytes = n(central,position+24,4)
            let nameLength = Int(n(central,position+28,2)), extra = Int(n(central,position+30,2)), comment = Int(n(central,position+32,2))
            let mode = (n(central,position+38,4) >> 16) & 0xf000
            var local = n(central,position+42,4)
            guard flags & 65 == 0, [0,8].contains(method), [0,0x8000,0x4000].contains(mode), n(central,position+34,2) == 0,
                  nameLength > 0, nameLength < 128, position + 46 + nameLength + extra + comment <= central.count,
                  let name = String(data: central.subdata(in: position+46..<position+46+nameLength), encoding: .utf8), names.insert(name).inserted else { throw invalidZip() }
            // The bundled minizip writer uses ZIP64 sizes even for tiny files.
            // Decode the required sentinel fields, then apply the same small-package bounds.
            if bytes == 0xffffffff || compressed == 0xffffffff || local == 0xffffffff {
                var cursor = position + 46 + nameLength
                let extraEnd = cursor + extra
                var zip64: Range<Int>?
                while cursor + 4 <= extraEnd {
                    let tag = n(central,cursor,2), length = Int(n(central,cursor+2,2)); cursor += 4
                    guard cursor + length <= extraEnd else { throw invalidZip() }
                    if tag == 1 { guard zip64 == nil else { throw invalidZip() }; zip64 = cursor..<cursor+length }
                    cursor += length
                }
                guard cursor == extraEnd, let zip64 else { throw invalidZip() }
                var field = zip64.lowerBound
                func next64() throws -> UInt64 {
                    guard field + 8 <= zip64.upperBound else { throw invalidZip() }
                    defer { field += 8 }; return n(central,field,8)
                }
                if bytes == 0xffffffff { bytes = try next64() }
                if compressed == 0xffffffff { compressed = try next64() }
                if local == 0xffffffff { local = try next64() }
            }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let top = parts[0]
            var allowed = ["manifest.json", "sharing-info.json"].contains(name)
            if parts.count == 1, top.hasSuffix(".sharing.json") { allowed = canonicalID(String(top.dropLast(".sharing.json".count))) != nil }
            if parts.count == 1, top.hasSuffix(".voice.gguf") { allowed = canonicalID(String(top.dropLast(".voice.gguf".count))) != nil }
            if parts.count == 1, top.hasSuffix(".reference.wav") { allowed = canonicalID(String(top.dropLast(".reference.wav".count))) != nil }
            if parts.count == 2, top.hasSuffix(".original"), canonicalID(String(top.dropLast(".original".count))) != nil {
                allowed = ["", "manifest.json", "audio.wav", "audio.m4a", "audio.wav.lzfse"].contains(parts[1])
            }
            let maximum: UInt64 = name == "manifest.json" ? 1024 * 1024 : name.hasSuffix("manifest.json") || name.hasSuffix("sharing.json") || name == "sharing-info.json" ? 65536 : name.hasSuffix(".voice.gguf") ? Self.maximumVoiceBytes : 256 * 1024 * 1024
            guard bytes <= maximum, compressed <= length, local <= offset, offset - local >= 30 else { throw invalidZip() }
            total += bytes
            guard allowed, total <= 1024 * 1024 * 1024,
                  (!name.hasSuffix("/") || bytes == 0) else {
                throw invalidZip()
            }
            let header = try read(local, 30)
            guard n(header,0,4) == 0x04034b50, n(header,6,2) == flags, n(header,8,2) == method,
                  n(header,26,2) == UInt64(nameLength) else { throw invalidZip() }
            let dataStart = local + 30 + UInt64(nameLength) + n(header,28,2)
            guard dataStart <= offset, compressed <= offset - dataStart,
                  try read(local+30,nameLength) == central.subdata(in: position+46..<position+46+nameLength) else { throw invalidZip() }
            try extract(name: name, method: method, start: dataStart, compressed: compressed, bytes: bytes, crc: n(central, position+16, 4))
            position += 46 + nameLength + extra + comment
        }
        guard position == central.count, names.contains("manifest.json") else { throw invalidZip() }
        return names
    }
    @discardableResult func importSharedVoice(realm: Realm, source: URL) throws -> String {
        guard let first = try importSharedVoices(realm: realm, source: source).first else { throw IrodoriAssetFailure(code: "format") }
        return first
    }
    /// Validate every member first, then publish the entire collection in the existing Realm transaction.
    @discardableResult func importSharedVoices(realm: Realm, source: URL,
                         progress: @Sendable (Int, Int) -> Void = { _,_ in }, catalogInfo: IrodoriCatalogProvenance? = nil,
                         catalogCompatibility: IrodoriVoiceCompatibility? = nil) throws -> [String] {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let scoped = source.startAccessingSecurityScopedResource(); defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let container = fm.temporaryDirectory.appendingPathComponent("IrodoriVoiceImport-" + UUID().uuidString)
        try fm.createDirectory(at: container, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: container) }
        // Validate and extract one private snapshot; a File Provider may update the selected file.
        let snapshot = container.appendingPathComponent("incoming.zip")
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let declared = try input.seekToEnd()
        guard declared >= 22, declared <= 512 * 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
        try input.seek(toOffset: 0)
        guard fm.createFile(atPath: snapshot.path, contents: nil) else { throw IrodoriAssetFailure(code: "missing") }
        let output = try FileHandle(forWritingTo: snapshot); defer { try? output.close() }
        var copied: UInt64 = 0
        while let data = try input.read(upToCount: 65536), !data.isEmpty {
            try Task.checkCancellation(); copied += UInt64(data.count)
            guard copied <= declared else { throw IrodoriAssetFailure(code: "format") }
            try output.write(contentsOf: data)
        }
        guard copied == declared else { throw IrodoriAssetFailure(code: "format") }
        try output.close()
        let stage = container.appendingPathComponent("payload")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let names = try Self.validateSharedZip(snapshot, extractingTo: stage)
        let manifestURL = stage.appendingPathComponent("manifest.json")
        guard try Self.stamp(manifestURL).1 <= 1024 * 1024 else { throw IrodoriAssetFailure(code: "format") }
        let manifestData = try Data(contentsOf: manifestURL)
        guard let manifest = try JSONSerialization.jsonObject(with: manifestData) as? [String: Any] else { throw IrodoriAssetFailure(code: "format") }
        let format = manifest["format"] as? String
        guard manifest["format"] == nil || format == "irodori-voice-share/1" || format == "irodori-voice-bundle/1" else { throw IrodoriAssetFailure(code: "format") }
        let archive = try JSONDecoder().decode(Archive.self, from: manifestData)
        let batch = format == "irodori-voice-bundle/1"
        guard archive.version == 1, !archive.voices.isEmpty, archive.voices.count <= (batch ? Self.maximumSharedVoices : 1),
              Set(archive.voices.map(\.id)).count == archive.voices.count else { throw IrodoriAssetFailure(code: "format") }
        if let info = catalogInfo {
            guard info.isValid, !batch, archive.voices.count == 1,
                  archive.voices[0].id == info.internalVoiceID,
                  archive.voices[0].contentSHA256 == info.voiceSHA256,
                  catalogCompatibility?.isValid == true,
                  archive.voices[0].compatibility == catalogCompatibility else { throw IrodoriAssetFailure(code: "corrupt") }
        }
        var permitted: Set<String> = ["manifest.json"]
        if !batch { permitted.insert("sharing-info.json") }
        for record in archive.voices {
            guard Self.canonicalID(record.id) == record.id, !record.isDeleted, !record.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, record.displayName.utf8.count <= 4096, names.contains(record.id + ".voice.gguf") else { throw IrodoriAssetFailure(code: "format") }
            permitted.formUnion([record.id + ".voice.gguf", record.id + ".reference.wav"])
            if batch { permitted.insert(record.id + ".sharing.json") }
            for name in ["", "manifest.json", "audio.wav", "audio.m4a", "audio.wav.lzfse"] { permitted.insert(record.id + ".original/" + name) }
        }
        guard names.isSubset(of: permitted) else { throw IrodoriAssetFailure(code: "format") }
        mutationLock.lock(); defer { mutationLock.unlock() }
        realm.refresh()
        var imported: [Record] = []; var infos: [String: SharingInformation] = [:]
        for (index, record) in archive.voices.enumerated() {
            try Task.checkCancellation()
            if names.contains(record.id + ".reference.wav") {
                guard !names.contains(where: { $0.hasPrefix(record.id + ".original/") }) else { throw IrodoriAssetFailure(code: "format") }
                _ = try IrodoriReferenceAudioStore.importAudio(source: stage.appendingPathComponent(record.id + ".reference.wav"), destination: stage.appendingPathComponent(record.id + ".original"))
            }
            let infoName = batch ? record.id + ".sharing.json" : "sharing-info.json"
            var info: SharingInformation = .unknown
            if names.contains(infoName) {
                let url = stage.appendingPathComponent(infoName)
                guard try Self.stamp(url).1 <= 65536 else { throw IrodoriAssetFailure(code: "format") }
                info = try JSONDecoder().decode(SharingInformation.self, from: Data(contentsOf: url))
                guard info.valid else { throw IrodoriAssetFailure(code: "format") }
            }
            let id = (try deletedIDsUnlocked()).contains(record.id) || realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: record.id) != nil || fm.fileExists(atPath: sharingURL(record.id).path) ? UUID().uuidString.lowercased() : record.id
            if id != record.id {
                for suffix in [".voice.gguf", ".reference.wav", ".original"] {
                    let old = stage.appendingPathComponent(record.id + suffix)
                    if fm.fileExists(atPath: old.path) { try fm.moveItem(at: old, to: stage.appendingPathComponent(id + suffix)) }
                }
            }
            var binding = record.compatibility
            if let catalogInfo { binding.catalogInfo = catalogInfo }
            imported.append(Record(id: id, displayName: record.displayName, contentSHA256: record.contentSHA256, compatibility: binding, isDeleted: false, updatedDate: Date()))
            infos[id] = info; progress(index + 1, archive.voices.count)
        }
        guard Set(imported.map(\.id)).count == imported.count else { throw IrodoriAssetFailure(code: "immutable") }
        try JSONEncoder().encode(Archive(version: 1, voices: imported)).write(to: manifestURL, options: .atomic)
        var written: [URL] = []; var completed = false
        defer { if !completed { for url in written { try? fm.removeItem(at: url) } } }
        try fm.createDirectory(at: sharingDirectory, withIntermediateDirectories: true)
        for record in imported {
            try Task.checkCancellation()
            let url = sharingURL(record.id)
            // Every chosen ID is new: never overwrite existing conditions or a live library entry.
            guard !fm.fileExists(atPath: url.path) else { throw IrodoriAssetFailure(code: "immutable") }
            try JSONEncoder().encode(infos[record.id]!).write(to: url, options: .atomic); written.append(url)
        }
        try Task.checkCancellation()
        // All imported IDs are new and all records are live. Do not run unrelated deletion cleanup after the atomic commit.
        try restoreArchive(realm: realm, source: stage, includeOriginals: true, reconcileAfterPublish: false)
        completed = true
        return imported.map(\.id)
    }
}
