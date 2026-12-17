#if !os(watchOS) && !targetEnvironment(macCatalyst)
import Foundation
import CryptoKit

struct IrodoriModelCatalog: Codable, Equatable, Sendable {
    static let catalogVersion = 3
    static let speechCommit = "c659394d7bcd912fd7e0c8721c42e3c39e428670"
    static let supportedRuntime = "0.19.0"
    static var bundledCommit:String {
        guard let url=Bundle.main.url(forResource:"IrodoriRuntimeBuild",withExtension:"json"),let data=try? Data(contentsOf:url),data.count <= 16384,
              let value=try? JSONSerialization.jsonObject(with:data) as? [String:Any],value["version"] as? String == IrodoriVoiceAssetStore.runtimeVersion,
              let commit=value["speech_commit"] as? String else {return ""}
        return commit
    }
    struct Context: Sendable {
        let runtime: String
        let commit: String
        var iosMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        var gpuFamily: Int = IrodoriConfiguration.supported && !IrodoriRuntime.isCPUOnlyPlaybackDevice ? 7 : 0
        var isMFCPUProbe: Bool = IrodoriRuntime.isCPUOnlyPlaybackDevice
        func isVoiceDesignOnly(_ model: Entry) -> Bool {
            isMFCPUProbe && model.sha256 == IrodoriRuntime.captionCPUModelSHA256
        }
        func canUse(_ model: Entry) -> Bool {
            model.minimumIOS <= iosMajor && (isMFCPUProbe
                ? model.sha256 == IrodoriRuntime.mfCPUModelSHA256 || model.pddSteps != nil || isVoiceDesignOnly(model)
                : model.gpuFamily <= gpuFamily)
        }
        func canOfferNewDownload(_ model: Entry) -> Bool {
            model.isListedForNewDownload && canUse(model) && !isVoiceDesignOnly(model)
        }
        func canSelectForPlayback(_ model: Entry) -> Bool { canUse(model) && !isVoiceDesignOnly(model) }
        static var current: Self { .init(runtime:IrodoriVoiceAssetStore.runtimeVersion,commit:IrodoriModelCatalog.bundledCommit) }
    }
    struct Requirements: Codable, Equatable, Sendable {
        var runtime: String
        var speechCommit: String
    }
    struct License: Codable, Equatable, Sendable {
        var kind: String
        var title: String
        var text: String
        var url: String
        var digest: String { IrodoriVoiceAssetStore.digest(try! JSONEncoder.sorted.encode(self)) }
    }
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var family: String
        var format: String
        var repository: String
        var revision: String
        var filename: String
        var url: String
        var sha256: String
        var bytes: UInt64
        var language: String
        var minimumIOS: Int
        var gpuFamily: Int
        var license: License
        var expectedLayout: UInt64? {
            switch (family, format) {
            case ("irodori-small-mf-v4.1", "gguf3-irodori-layout2"): return 2
            case ("irodori-small-v5", "gguf3-irodori-layout4"): return 4
            case ("irodori-small-mf-v5", "gguf3-irodori-layout5"): return 5
            case ("irodori-small-pdd4-v5", "gguf3-irodori-layout6"), ("irodori-small-pdd2-v5", "gguf3-irodori-layout6"): return 6
            default: return nil
            }
        }
        var isListedForNewDownload: Bool { expectedLayout == 4 || expectedLayout == 6 }
        var pddSteps: Int? {
            guard expectedLayout == 6 else { return nil }
            return family == "irodori-small-pdd4-v5" ? 4 : 2
        }
        // A display-only title must not invalidate consent already recorded for this artifact.
        var displayedLicenseTitle: String {
            pddSteps == nil ? license.title : NSLocalizedString("IrodoriPDD_LicenseTitle", comment: "PDD model and decoder license heading")
        }
        var consentKey: String { IrodoriVoiceAssetStore.digest(Data((sha256 + "|" + license.digest).utf8)) }
        func sameArtifact(as other: Self) -> Bool {
            id == other.id && name == other.name && family == other.family && format == other.format && repository == other.repository && revision == other.revision && filename == other.filename && sha256 == other.sha256 && bytes == other.bytes && language == other.language && minimumIOS == other.minimumIOS && gpuFamily == other.gpuFamily
        }
    }
    var version: Int
    var requirements: Requirements
    var models: [Entry]
    static func publicHTTPS(_ raw: String) -> URL? {
        guard raw.utf8.count <= 4096,let url=URL(string:raw),url.scheme == "https",url.user == nil,url.password == nil,url.fragment == nil,url.port == nil || url.port == 443,
              let host=url.host?.lowercased(),host.contains("."),!host.hasPrefix("."),!host.hasSuffix("."),!host.hasSuffix(".local"),!host.hasSuffix(".localhost"),
              host.utf8.allSatisfy({(97...122).contains($0)||(48...57).contains($0)||$0 == 45||$0 == 46}),host.utf8.contains(where:{(97...122).contains($0)}),!host.contains("..") else { return nil }
        guard !url.pathComponents.contains(".."),!url.pathComponents.contains(".") else {return nil}
        return url
    }
    func validate(context: Context, approved: [Entry] = embedded.models) throws {
        // The catalog describes compatibility with the bundled speech runtime,
        // not the app's marketing version. The schema and artifact checks are independent.
        guard version == Self.catalogVersion,
              requirements.runtime == context.runtime,requirements.speechCommit == context.commit,
              models.count <= 64,Set(models.map(\.id)).count == models.count else { throw Failure.invalidCatalog }
        for model in models {
            guard let known=approved.first(where:{$0.id == model.id}),model.sameArtifact(as:known),
                  model.minimumIOS <= context.iosMajor,context.isMFCPUProbe || model.gpuFamily <= context.gpuFamily,
                  model.expectedLayout != nil,model.bytes > 0,model.bytes <= 8*1024*1024*1024,
                  IrodoriVoiceCompatibility.validHash(model.sha256),model.revision.count == 40,model.revision.utf8.allSatisfy({(48...57).contains($0)||(97...102).contains($0)}),
                  let url=Self.publicHTTPS(model.url),url.pathComponents.contains(model.revision)||url.pathComponents.contains(model.sha256),url.pathExtension.lowercased() == "gguf",
                  model.name.count <= 160,model.license.kind == "MIT+Apache-2.0",model.license.title == known.license.title,model.license.title.count <= 200,!model.license.text.isEmpty,model.license.text.utf8.count <= 32768,let terms=Self.publicHTTPS(model.license.url),terms.pathComponents.contains(model.revision) || terms.pathComponents.contains(model.sha256) else { throw Failure.invalidCatalog }
        }
    }
    enum Failure: LocalizedError {
        case invalidCatalog, consent, http(Int), range, size, hash, format, busy, storage
        var errorDescription: String? {
            switch self {
            case .invalidCatalog:return NSLocalizedString("IrodoriUI_Error_invalidCatalog", comment: "")
            case .consent:return NSLocalizedString("IrodoriUI_Error_consent", comment: "")
            case .http(let code):return String(format: NSLocalizedString("IrodoriUI_Error_http", comment: ""), code)
            case .range:return NSLocalizedString("IrodoriUI_Error_range", comment: "")
            case .size:return NSLocalizedString("IrodoriUI_Error_size", comment: "")
            case .hash:return NSLocalizedString("IrodoriUI_Error_hash", comment: "")
            case .format:return NSLocalizedString("IrodoriUI_Error_format", comment: "")
            case .busy:return NSLocalizedString("IrodoriUI_Error_busy", comment: "")
            case .storage:return NSLocalizedString("IrodoriUI_Error_storage", comment: "")
            }
        }
    }
    // Include installed-only legacy artifacts as well as current downloads.
    static let supportedMainModelLayouts = Set(embedded.models.compactMap(\.expectedLayout))

    static var pinnedVoiceDesignCPUEntry: Entry? {
        embedded.models.first { $0.sha256 == IrodoriRuntime.captionCPUModelSHA256 }
    }

    static var embedded: Self {
        let revision="9db7da1bec3d1069ef8e29732e0497be60c7b047"
        let repository="sakasegawa/Irodori-TTS-v4.1-Small-MF-GGUF"
        let license=License(kind:"MIT+Apache-2.0",title:NSLocalizedString("IrodoriL10n_Small_MF_MIT_codec_foundation_Apache_2_0", value: "Small-MF: MIT / codec foundation: Apache-2.0", comment: "Irodori and AI interface"),text:NSLocalizedString("IrodoriL10n_The_model_and_codec_use_MIT_the_codec_foundation_uses_Apache_2_0_Fol", value: "The model and codec use MIT; the codec foundation uses Apache-2.0. Follow each license, including retaining copyright notices, license text, and required NOTICE files. The model publisher prohibits cloning a real person's voice or using a voice to impersonate them without their explicit permission. It also prohibits generating misleading misinformation. The publisher notes that voices generated from descriptions may coincidentally resemble real people, and that users are responsible for their use. Read the full model card and LICENSE-MIT / LICENSE-APACHE-2.0 at the pinned revision below. This does not constitute acceptance of the Large model's Gemma terms.", comment: "Irodori and AI interface"),url:"https://huggingface.co/\(repository)/blob/\(revision)/README.md")
        let artifacts: [(id: String, type: String, bytes: UInt64, hash: String)] = [
            ("q4_k", "Q4_K", 863926048, "1913bf74000a3300c703eb91c985a4e5c4d7a2bbeb0cc7fe07d1583c4fea9729"),
            ("q5_k", "Q5_K", 949728032, "9f5516a00afc6411d5e9cd825fccc8cf00ce4157f973f6657ebb2f9e04eacf60"),
            ("q6_k", "Q6_K", 1040893024, "2feadbb66d5c053cf7fddcd02514b2339c79af4afa38aa00357d9aa6dff0ff96"),
            ("q8_0", "Q8_0", 1207133984, "2d161b0bbcd74f906f6b07e03d031075f8ae916db1b8bd4daf16cb37b451086a"),
            ("f16", "F16", 1920321792, "e237dc3eefe469b8bba87872beacf12fb7fe00dbdf85767edca8ec04ab910d13")
        ]
        var models = artifacts.map { artifact in
            let filename = "Irodori-TTS-866M-MF-v4.1-\(artifact.type).gguf"
            return Entry(id:"irodori-small-mf-v4.1-\(artifact.id)",name:"Irodori-TTS v4.1 Small-MF \(artifact.type)",family:"irodori-small-mf-v4.1",format:"gguf3-irodori-layout2",repository:repository,revision:revision,filename:filename,url:"https://huggingface.co/\(repository)/resolve/\(revision)/\(filename)",sha256:artifact.hash,bytes:artifact.bytes,language:"ja",minimumIOS:16,gpuFamily:7,license:license)
        }
        let v5Repository = "sakasegawa/Irodori-TTS-v5-Small-GGUF"
        let v5Revision = "2ee8d8a2446038ea34ef09d55f5c0ad51251af33"
        let v5File = "Irodori-TTS-1.3B-v5-Q4_K.gguf"
        let v5License = License(kind: license.kind,
            title: NSLocalizedString("IrodoriV5_LicenseTitle", comment: ""),
            text: license.text, url: "https://huggingface.co/\(v5Repository)/blob/\(v5Revision)/README.md")
        models.append(.init(id: "irodori-small-v5-q4_k", name: "Irodori-TTS v5 Small Q4_K", family: "irodori-small-v5",
            format: "gguf3-irodori-layout4", repository: v5Repository, revision: v5Revision, filename: v5File,
            url: "https://huggingface.co/\(v5Repository)/resolve/\(v5Revision)/\(v5File)",
            sha256: "aa211fe4f6da4f21fedf19099e4b468c06401aedf633d9c382dc88933c45e0f3", bytes: 1114537056,
            language: "ja", minimumIOS: 16, gpuFamily: 7, license: v5License))
        let mfRepository = "sakasegawa/Irodori-TTS-v5-Small-MF-GGUF"
        let mfRevision = "6b7f6db8ff613a2c176af66abca74abef3164246"
        let mfFile = "Irodori-TTS-1.3B-MF-v5-Q8_0.gguf"
        let mfLicense = License(kind: v5License.kind, title: v5License.title, text: v5License.text,
            url: "https://huggingface.co/\(mfRepository)/blob/\(mfRevision)/README.md")
        models.append(.init(id: "irodori-small-mf-v5-q8_0", name: "Irodori-TTS v5 Small-MF Q8_0", family: "irodori-small-mf-v5",
            format: "gguf3-irodori-layout5", repository: mfRepository, revision: mfRevision, filename: mfFile,
            url: "https://huggingface.co/\(mfRepository)/resolve/\(mfRevision)/\(mfFile)",
            sha256: "4f490910588f6ca63165a397c822f7435d438830bbcbb68b36682c96b163d507", bytes: 1647491296,
            language: "ja", minimumIOS: 16, gpuFamily: 7, license: mfLicense))
        let pddArtifacts: [(Int, String, UInt64, String)] = [
            (4, "555e378bc9b97d75ea17888bfc2c03dcd256d479", 1759757216, IrodoriRuntime.pdd4CPUModelSHA256),
            (2, "e74afc94f947742e59ffbbcd85f5ce6c851b72a5", 1759669920, IrodoriRuntime.pdd2CPUModelSHA256)
        ]
        let pddModels = pddArtifacts.map { steps, revision, size, hash in
            let repository = "sakasegawa/Irodori-TTS-v5-Small-PDD-\(steps)step-GGUF"
            let filename = "Irodori-TTS-1.3B-PDD-\(steps)step-v5-Q8_0.gguf"
            let terms = License(kind: license.kind, title: v5License.title, text: license.text,
                                url: "https://huggingface.co/\(repository)/blob/\(revision)/README.md")
            return Entry(id: "irodori-small-pdd\(steps)-v5-q8_0", name: "Irodori-TTS v5 Small PDD\(steps) Q8_0",
                family: "irodori-small-pdd\(steps)-v5", format: "gguf3-irodori-layout6", repository: repository, revision: revision,
                filename: filename, url: "https://huggingface.co/\(repository)/resolve/\(revision)/\(filename)",
                sha256: hash, bytes: size, language: "ja", minimumIOS: 18, gpuFamily: 7, license: terms)
        }
        models.insert(contentsOf: pddModels, at: artifacts.count)
        return .init(version:catalogVersion,requirements:.init(runtime:supportedRuntime,speechCommit:speechCommit),models:models)
    }
}

/// An additive, separately signed catalog. An unsigned v3 response cannot add models
/// or alter their identity. The signing key is not in the app or the Pages repository.
struct IrodoriSignedModelAdditions: Codable, Equatable, Sendable {
    static let domain = Data("NovelSpeaker Irodori model additions v1\n".utf8)
    static let maximumEnvelopeBytes = 192 * 1024
    static let maximumPayloadBytes = 128 * 1024
    static let publicKey = Data(base64Encoded: "QWM/yBeq95I4M8gLAWGUVk79YjvWNg9g5reUnhHtkFg=")!
    static let source = URL(string: "https://raw.githubusercontent.com/limura/NovelSpeaker/gh-pages/data/IrodoriModelAdditions-0.19.0.json")!

    struct Envelope: Codable {
        let payload: Data
        let signature: Data
    }
    let version: Int
    let sequence: UInt64
    let requirements: IrodoriModelCatalog.Requirements
    let models: [IrodoriModelCatalog.Entry]

    static func verified(_ bytes: Data, key: Data, context: IrodoriModelCatalog.Context,
                         builtIn: [IrodoriModelCatalog.Entry]) throws -> Self {
        let decoder = JSONDecoder()
        guard bytes.count <= maximumEnvelopeBytes,
              let envelope = try? decoder.decode(Envelope.self, from: bytes),
              !envelope.payload.isEmpty, envelope.payload.count <= maximumPayloadBytes,
              envelope.signature.count == 64,
              let signer = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              signer.isValidSignature(envelope.signature, for: domain + envelope.payload),
              let catalog = try? decoder.decode(Self.self, from: envelope.payload),
              catalog.version == 1, catalog.sequence > 0,
              catalog.requirements.runtime == context.runtime,
              catalog.requirements.speechCommit == context.commit,
              catalog.models.count <= 32,
              Set(catalog.models.map(\.id)).count == catalog.models.count,
              Set(catalog.models.map(\.sha256)).count == catalog.models.count else {
            throw ModelFailure.invalidCatalog
        }
        let builtInIDs = Set(builtIn.map(\.id))
        let builtInHashes = Set(builtIn.map(\.sha256))
        for entry in catalog.models {
            let repo = entry.repository.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !builtInIDs.contains(entry.id), !builtInHashes.contains(entry.sha256),
                  entry.id.hasPrefix("signed-"), entry.id.utf8.count <= 96, safeComponent(entry.id),
                  !entry.name.isEmpty, entry.name.utf8.count <= 240,
                  repo.count == 2, repo.allSatisfy(safeComponent),
                  entry.revision.utf8.count == 40, isLowercaseHex(entry.revision),
                  entry.filename.hasSuffix(".gguf"), safeComponent(entry.filename),
                  hasPinnedURL(entry.url, repository: repo, operation: "resolve", revision: entry.revision, filename: entry.filename),
                  IrodoriVoiceCompatibility.validHash(entry.sha256), isLowercaseHex(entry.sha256),
                  entry.bytes > 0, entry.bytes <= 8 * 1024 * 1024 * 1024,
                  entry.language == "ja", (18...99).contains(entry.minimumIOS), entry.gpuFamily == 7,
                  entry.expectedLayout == 4 || entry.expectedLayout == 6,
                  entry.license.kind == "MIT+Apache-2.0",
                  !entry.license.title.isEmpty, entry.license.title.utf8.count <= 240,
                  !entry.license.text.isEmpty, entry.license.text.utf8.count <= 8192,
                  hasPinnedURL(entry.license.url, repository: repo, operation: "blob", revision: entry.revision, filename: nil)
            else { throw ModelFailure.invalidCatalog }
        }
        return catalog
    }

    private static func safeComponent(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 180 && !value.hasPrefix(".") &&
        value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private static func isLowercaseHex(_ value: String) -> Bool {
        value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func hasPinnedURL(_ raw: String, repository: [String], operation: String,
                                     revision: String, filename: String?) -> Bool {
        guard let url = IrodoriModelCatalog.publicHTTPS(raw),
              url.host == "huggingface.co", url.query == nil, url.port == nil else { return false }
        let parts = url.pathComponents
        guard parts.count == 6, Array(parts.prefix(5)) == ["/"] + repository + [operation, revision],
              let last = parts.last, safeComponent(last) else { return false }
        return filename.map { last == $0 } ?? (last == "README.md" || last.hasPrefix("LICENSE"))
    }

    static func readEnvelope(_ url: URL) -> Data? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maximumEnvelopeBytes else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Fixed source, independent of the general (unsigned) RemoteConfig cache.
    static func fetch() async -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(from: source)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url == source, http.expectedContentLength <= Int64(maximumEnvelopeBytes) else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumEnvelopeBytes else { return nil }
                data.append(byte)
            }
            return data
        } catch { return nil }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder { let encoder=JSONEncoder();encoder.outputFormatting = [.sortedKeys];return encoder }
}

/// Last-known-valid cache is separate from the general RemoteConfig HTTP cache.
actor IrodoriModelCatalogStore {
    private let root: URL
    private let context: IrodoriModelCatalog.Context
    private let approved: [IrodoriModelCatalog.Entry]
    private var current: IrodoriModelCatalog
    init(root: URL, context: IrodoriModelCatalog.Context = .current, embedded: IrodoriModelCatalog = .embedded) {
        self.root=root;self.context=context;self.approved=embedded.models;self.current=embedded
        let url=root.appendingPathComponent("valid-catalog.json")
        if let data=try? Data(contentsOf:url),data.count <= 1024*1024,let catalog=try? JSONDecoder().decode(IrodoriModelCatalog.self,from:data),(try? catalog.validate(context:context,approved:embedded.models)) != nil {current=catalog}
    }
    func catalog() -> IrodoriModelCatalog { current }
    /// Missing, malformed and incompatible overrides retain the last valid catalog.
    @discardableResult func accept(_ data: Data?) -> Bool {
        guard let data,data.count <= 1024*1024,let candidate=try? JSONDecoder().decode(IrodoriModelCatalog.self,from:data),(try? candidate.validate(context:context,approved:approved)) != nil else {return false}
        do {try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true);try data.write(to:root.appendingPathComponent("valid-catalog.json"),options:.atomic)} catch {return false}
        current=candidate;return true
    }
    func approvedEntries() -> [IrodoriModelCatalog.Entry] { approved }
}
#endif
