#if !os(watchOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import AVFoundation
import RealmSwift
import UniformTypeIdentifiers

struct IrodoriVoiceAssetRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let state: IrodoriVoiceAssetStore.State
    var status: String {
        switch state {
        case .ready: return NSLocalizedString("IrodoriL10n_Available", value: "Available", comment: "Irodori and AI interface")
        case .missing: return NSLocalizedString("IrodoriL10n_Voice_file_not_downloaded_import_the_corresponding_file", value: "Voice file not downloaded: import the corresponding file", comment: "Irodori and AI interface")
        case .conflict: return NSLocalizedString("IrodoriL10n_Voice_ID_and_content_conflict_restore_the_original_voice_or_register", value: "Voice ID and content conflict: restore the original voice or register with a different ID", comment: "Irodori and AI interface")
        case .deleted: return NSLocalizedString("IrodoriL10n_Deleted", value: "Deleted", comment: "Irodori and AI interface")
        case .corrupt: return NSLocalizedString("IrodoriL10n_Corrupt_voice_data_register_again_as_a_different_voice", value: "Corrupt voice data: register again as a different voice", comment: "Irodori and AI interface")
        case .incompatible: return NSLocalizedString("IrodoriL10n_Incompatible_model_configure_a_supported_main_model", value: "Incompatible model: configure a supported main model", comment: "Irodori and AI interface")
        case .modelMissing: return NSLocalizedString("IrodoriL10n_Main_model_not_configured_or_downloaded", value: "Main model not configured or downloaded", comment: "Irodori and AI interface")
        }
    }
}

struct IrodoriLinkedSpeaker: Identifiable, Equatable {
    let id: String
    let name: String
}

struct IrodoriBatchSpeakerResult: Identifiable, Equatable {
    let id: String // voice identity, not a new speaker primary key
    let name: String
    let speakerID: String?
    let error: String?
}

/// A catalog endpoint must be supplied by the user/product configuration. No guessed host.
struct IrodoriVoiceCatalogConfiguration: Equatable {
    let endpoint: URL?
    init(endpoint: URL? = nil) throws {
        if let endpoint, endpoint.scheme != "https" || endpoint.host == nil { throw IrodoriAssetFailure(code: "format") }
        self.endpoint = endpoint
    }
}

@MainActor
final class IrodoriVoiceRegistrationModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var libraryError: String?
    func reportLibraryError(_ error: Error) {
        if !closed, !Task.isCancelled, !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled {
            status = ""
            libraryError = error.localizedDescription
        }
    }

    @Published var shareOutput: IrodoriVoiceAssetStore.SharedVoice?
    private var archiveWork = false
    private var shareDirectory: URL?
    func clearShareOutput() {
        if let shareDirectory { try? FileManager.default.removeItem(at: shareDirectory) }
        shareDirectory = nil; shareOutput = nil
    }
    func originalAvailable(_ row: IrodoriVoiceAssetRow) -> Bool { store.hasOriginal(voiceID: row.id) }
    func export(_ row: IrodoriVoiceAssetRow, includeOriginal: Bool) {
        guard !closed, !busy, !playing else { return }
        clearShareOutput(); busy = true; archiveWork = true
        let store = store
        do {
            let configuration = try realmProvider().configuration
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; archiveWork = false; work = nil }
                let worker = Task.detached(priority: .utility) {
                    try store.exportVoice(realm: Realm(configuration: configuration), voiceID: row.id, includeOriginal: includeOriginal)
                }
                do {
                    let output = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    guard !closed, !Task.isCancelled, isForeground(), StorefrontFeaturePolicy.allowsOptionalFeatures else {
                        try? FileManager.default.removeItem(at: output.directory); return
                    }
                    shareDirectory = output.directory; shareOutput = output
                } catch { reportLibraryError(error) }
            }
        } catch { busy = false; archiveWork = false; reportLibraryError(error) }
    }
    func importSharedVoice(_ source: URL) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy else { return }
        guard IrodoriVoiceAssetStore.isVoiceArchive(source) else { libraryError = NSLocalizedString("IrodoriShare_DedicatedRequired", comment: ""); return }
        stopAudio(); busy = true; archiveWork = true; batchWorking = true; batchProgress = NSLocalizedString("IrodoriBatch_ImportPreparing", comment: "")
        let store = store
        do {
            let configuration = try realmProvider().configuration
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; archiveWork = false; batchWorking = false; work = nil; reload() }
                let worker = Task.detached(priority: .utility) { try store.importSharedVoices(realm: Realm(configuration: configuration), source: source) }
                do {
                    let ids = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    guard !closed, let id = ids.first else { return }
                    let realm = try realmProvider(); realm.refresh()
                    guard let record = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id), !record.isDeleted else { throw IrodoriAssetFailure(code: "missing") }
                    discard(); discardMedia()
                    lastRegisteredID = id
                    NotificationCenter.default.post(name: Notification.Name("IrodoriVoiceImportCompleted"), object: nil)
                    reload(); status = String(ids.count) + NSLocalizedString("IrodoriBatch_Imported", comment: "")
                } catch { if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriBatch_ImportCancelled", comment: "") } else { reportLibraryError(error) } }
            }
        } catch { busy = false; archiveWork = false; batchWorking = false; reportLibraryError(error) }
    }

    @Published var duplicateScan: IrodoriVoiceAssetStore.DuplicateScan?
    func scanDuplicates() {
        guard !closed, !busy, !playing else { return }
        duplicateScan = nil; busy = true; archiveWork = true; batchWorking = true; batchProgress = "0"
        batchGeneration &+= 1; let generation = batchGeneration
        let store = store
        do {
            let configuration = try realmProvider().configuration
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; archiveWork = false; batchWorking = false; work = nil; reload() }
                let worker = Task.detached(priority: .utility) {
                    try store.scanDuplicates(realm: Realm(configuration: configuration)) { done, total in
                        Task { @MainActor [weak self] in
                            guard let self, !self.closed, self.batchGeneration == generation, self.batchWorking else { return }
                            self.batchProgress = String(done) + " / " + String(total)
                        }
                    }
                }
                do {
                    let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    guard !closed, !Task.isCancelled else { return }
                    duplicateScan = result; status = ""
                } catch { if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriDuplicate_Cancelled", comment: "") } else { reportLibraryError(error) } }
            }
        } catch { busy = false; archiveWork = false; batchWorking = false; reportLibraryError(error) }
    }
    func deleteDuplicate(_ row: IrodoriVoiceAssetRow, keeping: String, group: IrodoriVoiceAssetStore.DuplicateGroup) {
        guard !closed, !busy, !playing else { return }
        busy = true; archiveWork = true
        let store = store
        do {
            let configuration = try realmProvider().configuration
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; archiveWork = false; work = nil; reload() }
                let worker = Task.detached(priority: .utility) {
                    try store.deleteDuplicate(realm: Realm(configuration: configuration), id: row.id, keeping: keeping, expectedGroup: group)
                }
                do {
                    try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    duplicateScan = nil // force a fresh scan after each destructive operation.
                    status = NSLocalizedString("IrodoriDelete_Done", comment: "")
                } catch { reportLibraryError(error) }
            }
        } catch { busy = false; archiveWork = false; reportLibraryError(error) }
    }
    @Published var batchWorking = false
    @Published var batchProgress = ""
    @Published var batchResults: [IrodoriBatchSpeakerResult] = []
    @Published var batchInfo: [String: IrodoriVoiceAssetStore.SharingSummary] = [:]
    @Published var batchInfoError: String?
    private var batchSpeakerTokens: [UUID: [String: UUID]] = [:]
    private var batchGeneration: UInt64 = 0
    func cancelBatch() { work?.cancel() }
    func loadBatchInfo(_ ids: [String]) async {
        batchInfo = [:]; batchInfoError = nil
        let store = store
        do {
            let infos = try await Task.detached(priority: .utility) { try ids.map { try store.sharingSummary($0) } }.value
            guard !closed, !Task.isCancelled else { return }
            batchInfo = Dictionary(uniqueKeysWithValues: infos.map { ($0.id, $0) })
        } catch { batchInfoError = error.localizedDescription }
    }
    func createBatchSpeakers(_ jobs: [(IrodoriVoiceAssetRow, String)], requestID: UUID) {
        guard !closed, !busy, !jobs.isEmpty, jobs.count <= IrodoriVoiceAssetStore.maximumSharedVoices, Set(jobs.map { $0.0.id }).count == jobs.count else { return }
        stopAudio(); busy = true; archiveWork = true; batchWorking = true; batchResults = []; batchProgress = "0 / " + String(jobs.count)
        var tokens = batchSpeakerTokens[requestID] ?? [:]
        for (row, _) in jobs where tokens[row.id] == nil { tokens[row.id] = UUID() }
        batchSpeakerTokens[requestID] = tokens
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; archiveWork = false; batchWorking = false; work = nil; reload() }
            for (row, name) in jobs {
                if Task.isCancelled || closed || !StorefrontFeaturePolicy.allowsOptionalFeatures { break }
                let token = tokens[row.id]!
                if let existing = speakerCreationRequests[token] {
                    batchResults.append(.init(id: row.id, name: name, speakerID: existing, error: nil))
                } else {
                    do {
                        let id = try store.createSpeaker(realm: realmProvider(), assetID: row.id, displayName: name)
                        speakerCreationRequests[token] = id
                        batchResults.append(.init(id: row.id, name: name, speakerID: id, error: nil))
                    } catch { batchResults.append(.init(id: row.id, name: name, speakerID: nil, error: error.localizedDescription)) }
                }
                batchProgress = String(batchResults.count) + " / " + String(jobs.count)
                await Task.yield() // Cancellation and UI updates between bounded single-voice writes.
            }
            status = NSLocalizedString(Task.isCancelled ? "IrodoriBatch_PartialCancelled" : "IrodoriBatch_SpeakerFinished", comment: "")
            let failures = batchResults.compactMap { row in row.error.map { "\(row.name): \($0)" } }
            if !closed, !Task.isCancelled, !failures.isEmpty { libraryError = failures.joined(separator: "\n") }
        }
    }
    func exportBatch(_ rows: [IrodoriVoiceAssetRow], includeOriginals: Bool) {
        guard !closed, !busy, !rows.isEmpty else { return }
        stopAudio(); busy = true; archiveWork = true; batchWorking = true; batchProgress = "0 / " + String(rows.count)
        batchGeneration &+= 1; let generation = batchGeneration
        let store = store
        do {
            let config = try realmProvider().configuration
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; archiveWork = false; batchWorking = false; work = nil; reload() }
                let worker = Task.detached(priority: .utility) { [weak self] in
                    try store.exportVoices(realm: Realm(configuration: config), voiceIDs: rows.map(\.id), includeOriginals: includeOriginals) { done, total in
                        Task { @MainActor [weak self] in guard let self, !self.closed, self.batchGeneration == generation, self.batchWorking else { return }; self.batchProgress = String(done) + " / " + String(total) }
                    }
                }
                do {
                    let output = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    guard !closed, !Task.isCancelled, isForeground(), StorefrontFeaturePolicy.allowsOptionalFeatures else { try? FileManager.default.removeItem(at: output.directory); return }
                    shareDirectory = output.directory; shareOutput = output
                } catch { reportLibraryError(error) }
            }
        } catch { busy = false; archiveWork = false; batchWorking = false; reportLibraryError(error) }
    }

    @Published var deletionResults:[String:String]=[:]
    func deleteSelected(_ selected:[IrodoriVoiceAssetRow]) {
        guard !closed,!busy,!playing else{return}
        let targets=selected.filter(canDelete).map(\.id)
        deletionResults=Dictionary(uniqueKeysWithValues:selected.filter{!canDelete($0)}.map{($0.id,NSLocalizedString("IrodoriL10n_Excluded_because_it_is_in_use_or_cannot_be_deleted", value: "Excluded because it is in use or cannot be deleted", comment: "Irodori and AI interface"))})
        guard !targets.isEmpty else{return}
        do {
            let configuration=try realmProvider().configuration,store=store
            busy=true;archiveWork=true;batchWorking=true;batchProgress="0 / \(targets.count)"
            work=Task { [weak self] in
                guard let self else{return}
                defer{busy=false;archiveWork=false;batchWorking=false;work=nil;reload()}
                var failures:[String]=[]
                for (index,id) in targets.enumerated() {
                    if closed || Task.isCancelled{break}
                    let worker=Task.detached(priority:.utility){try store.permanentlyDelete(realm:Realm(configuration:configuration),id:id)}
                    do{try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()});deletionResults[id]=NSLocalizedString("IrodoriL10n_Deleted_5a150b", value: "Deleted", comment: "Irodori and AI interface")}
                    catch{deletionResults[id]=error.localizedDescription;failures.append("\(selected.first(where:{$0.id==id})?.name ?? id): \(error.localizedDescription)")}
                    batchProgress="\(index+1) / \(targets.count)";await Task.yield()
                }
                if !closed, !Task.isCancelled, !failures.isEmpty { libraryError = failures.joined(separator: "\n") }
            }
        }catch{reportLibraryError(error)}
    }

    @Published var rows: [IrodoriVoiceAssetRow] = []
    @Published var trashedRows: [IrodoriVoiceAssetRow] = []
    private var auditionLease: IrodoriVoiceAssetStore.UseLease?
    func canDelete(_ row: IrodoriVoiceAssetRow) -> Bool {
        !closed && !busy && !playing && !usedVoiceIDs.contains(row.id) && !store.isVoiceInUse(row.id)
            && (rows + trashedRows).contains { $0.id == row.id && $0.state != .deleted }
    }
    @discardableResult func permanentlyDelete(_ row: IrodoriVoiceAssetRow) -> Bool {
        guard !closed, !busy, !playing else { status = NSLocalizedString("IrodoriDelete_InUse", comment: ""); return false }
        do {
            let realm = try realmProvider(); realm.refresh()
            guard let current = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: row.id), !current.isDeleted else { throw IrodoriAssetFailure(code: "deleted") }
            // The store checks current references and native use leases under its mutation lock.
            try store.permanentlyDelete(realm: realm, id: row.id)
            reload(); status = NSLocalizedString("IrodoriDelete_Done", comment: ""); return true
        } catch { reload(); status = error.localizedDescription; return false }
    }
    @Published var usedVoiceIDs: Set<String> = []
    func setTrashed(_ row: IrodoriVoiceAssetRow, _ trashed: Bool) {
        guard !closed, !busy else { return }
        stopAudio()
        do {
            try store.setLibraryTrashed(realm: realmProvider(), id: row.id, trashed: trashed)
            reload()
        } catch { reportLibraryError(error) }
    }
    @Published var selectedID = ""
    @Published private(set) var lastRegisteredID: String?
    private var libraryChanges: [NotificationToken] = []
    @Published var status = ""
    @Published var busy = false
    @Published var adopting = false
    @Published private(set) var convertingVoice = false
    @Published private(set) var cancellingVoiceConversion = false
    @Published var playing = false
    @Published private(set) var auditioningVoiceID: String?
    @Published var capabilities: IrodoriVoiceCapabilities?
    @Published var capabilityMessage = NSLocalizedString("IrodoriL10n_Checking_model_capabilities", value: "Checking model capabilities…", comment: "Irodori and AI interface")
    @Published private(set) var needsModelSetup = false
    @Published var candidate: IrodoriPreparedVoice?
    @Published var name = NSLocalizedString("IrodoriL10n_New_voice", value: "New voice", comment: "Irodori and AI interface")
    @Published var caption = NSLocalizedString("IrodoriL10n_A_calm_bright_natural_voice", value: "A calm, bright, natural voice.", comment: "Irodori and AI interface")
    @Published var sampleText = NSLocalizedString("IrodoriL10n_There_is_a_book_I_am_reading_by_the_window", value: "There is a book I am reading by the window.", comment: "Irodori and AI interface")
    @Published var confirmationText = NSLocalizedString("SpeakSettingsTableViewController_ReadTheSentenceForTest", comment: "")
    @Published var seed = "1"
    @Published var steps = 4
    @Published var generationSpeed = 1.0
    @Published var captionWeight = 3.0
    // Only the generation form's inputs survive reopening. A candidate and its audio still
    // belong to the screen that created them. Nothing here is written to disk.
    private struct GenerationInputs {
        let caption: String
        let sampleText: String
        let seed: String
        let captionWeight: Double?
    }
    private static var lastGenerationInputs: GenerationInputs?
    private static var generationStepsByModel: [String: Int] = [:]
    private(set) var generationModelID: String?
    private var loadedGenerationInputs = false

    private func rememberGenerationSteps() {
        guard let id = generationModelID, let current = capabilities, current.steps else { return }
        Self.generationStepsByModel[id] = steps == current.defaultSteps ? nil : steps
    }

    func rememberGenerationInputs() {
        rememberGenerationSteps()
        let previous = Self.lastGenerationInputs
        Self.lastGenerationInputs = GenerationInputs(caption: caption, sampleText: sampleText, seed: seed,
            captionWeight: capabilities?.captionWeight != nil ? captionWeight : previous?.captionWeight)
    }
    @Published var media: IrodoriMediaInput?
    @Published var mediaStart = 0.0
    @Published var mediaEnd = 0.0
    @Published private(set) var mediaPosition: Double?
    @Published private(set) var mediaPaused = false
    @Published private(set) var previousMediaRange: (Double, Double)?
    private var committedMediaRange = (0.0, 0.0)
    private var previewStart: Double?
    private var previewEnd = 0.0
    private(set) var lastPlaybackSHA256 = ""
    func updateMediaPosition() {
        guard let start = previewStart, let player else { return }
        mediaPosition = min(previewEnd, start + player.currentTime)
    }
    func pauseOrResumeMedia() {
        guard let player, previewStart != nil else { return }
        updateMediaPosition()
        if player.isPlaying { player.pause(); playing = false; mediaPaused = true }
        else if player.currentTime < player.duration { playing = player.play(); mediaPaused = !playing }
    }
    func mediaRangeEdited() {
        guard media != nil else { return }
        let next = (mediaStart, mediaEnd)
        if next.0 != committedMediaRange.0 || next.1 != committedMediaRange.1 {
            previousMediaRange = committedMediaRange
            committedMediaRange = next
            stopAudio(preservePosition: true)
        }
    }
    func undoMediaRange() {
        guard !busy, media != nil, let previousMediaRange else { return }
        stopAudio(preservePosition: true)
        mediaStart = previousMediaRange.0; mediaEnd = previousMediaRange.1
        committedMediaRange = previousMediaRange; self.previousMediaRange = nil
    }
    func resetMediaRange() {
        guard !busy, let media else { return }
        mediaStart = 0; mediaEnd = media.duration; mediaRangeEdited()
    }
    func setMediaBoundary(start: Bool) {
        updateMediaPosition()
        guard let input = media, let position = mediaPosition else { return }
        let lower = start ? position : mediaStart, upper = start ? mediaEnd : position
        do { try IrodoriMediaImporter.validate(start: lower, end: upper, duration: input.duration) }
        catch { reportLibraryError(error); return }
        stopAudio(preservePosition: true)
        mediaStart = lower; mediaEnd = upper; mediaRangeEdited()
        status = NSLocalizedString("IrodoriL10n_Set_the_source_audio_playback_position_as_the", value: "Set the source audio playback position as the ", comment: "Irodori and AI interface") + (start ? NSLocalizedString("IrodoriL10n_start", value: "start", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_end", value: "end", comment: "Irodori and AI interface")) + NSLocalizedString("IrodoriL10n_point_Preview_the_changed_range_again", value: " point. Preview the changed range again.", comment: "Irodori and AI interface")
    }
    func auditionSource() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy, let url = candidate?.audition else { return }
        stopAudio()
        do { try play(Data(contentsOf: url)) }
        catch { stopAudio(); reportLibraryError(error) }
    }
    var currentVoice: IrodoriVoiceAssetRow {
        if let row = rows.first(where: { $0.id == selectedID }) { return row }
        if IrodoriVoiceAssetStore.isUnselectedVoice(selectedID) { return .init(id:"irodori",name:NSLocalizedString("IrodoriL10n_Voice_from_global_settings", value: "Voice from global settings", comment: "Irodori and AI interface"),state:.ready) }
        return .init(id:selectedID,name:NSLocalizedString("IrodoriL10n_Voice_information_pending_or_not_downloaded", value: "Voice information pending or not downloaded", comment: "Irodori and AI interface"),state:.missing)
    }
    func filteredVoices(_ query: String) -> [IrodoriVoiceAssetRow] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? rows : rows.filter { $0.id == auditioningVoiceID || $0.name.localizedCaseInsensitiveContains(text) }
    }
    func isAuditionActive(_ row: IrodoriVoiceAssetRow) -> Bool { auditioningVoiceID == row.id && (busy || playing) }
    func canAudition(_ row: IrodoriVoiceAssetRow) -> Bool { isAuditionActive(row) || (!busy && !playing && auditioningVoiceID == nil && row.state == .ready) }
    func toggleAudition(_ row: IrodoriVoiceAssetRow) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        if isAuditionActive(row) { stopLibraryAudition() }
        else if canAudition(row) { audition(row: row) }
    }
    func adjustSeed(_ delta: Int64) {
        guard let value = Int64(seed), (0...9_007_199_254_740_991).contains(value) else { return }
        seed = String(min(9_007_199_254_740_991, max(0, value + delta)))
    }
    func resetGenerationDefaults() {
        steps = capabilities?.defaultSteps ?? 4
        generationSpeed = capabilities?.speed?.initial ?? 1
        captionWeight = capabilities?.captionWeight?.initial ?? 3
    }
    let speakerID: String?
    var isSelectionMode: Bool { speakerID != nil }
    @Published private(set) var speakerReferences: [String: [IrodoriLinkedSpeaker]] = [:]
    @Published private(set) var creatingSpeaker = false
    private var speakerCreationRequests: [UUID: String] = [:]
    let backend: IrodoriVoicePreparing
    let store: IrodoriVoiceAssetStore
    private let realmProvider: () throws -> Realm
    private var work: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var rowsLoading: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var ownsAudioSession = false
    private var closed = false
    private var preparationSerial: UInt64 = 0
    private var preserveMediaOnCancellation = false
    private let isForeground: () -> Bool
    init(speakerID: String? = nil, backend: IrodoriVoicePreparing = IrodoriNativeVoicePreparer(), store: IrodoriVoiceAssetStore = .shared,
         realmProvider: @escaping () throws -> Realm = { try RealmUtil.GetRealm() },
         isForeground: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }) {
        Self.removePreviousProcessDrafts()
        self.speakerID = speakerID; self.backend = backend; self.store = store; self.realmProvider = realmProvider; self.isForeground = isForeground
    }
    // App-private tmp only; once before this process creates any drafts. Registered assets live elsewhere.
    static func removeAbandonedDrafts(in directory: URL) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
            if url.lastPathComponent.hasPrefix("IrodoriVoiceCandidate-") || url.lastPathComponent.hasPrefix("IrodoriMedia-") { try? fm.removeItem(at: url) }
        }
    }
    private static let cleanupPreviousDrafts: Void = { removeAbandonedDrafts(in: FileManager.default.temporaryDirectory) }()
    private static func removePreviousProcessDrafts() { _ = cleanupPreviousDrafts }
    var canGenerate: Bool {
        guard !busy, let caps = capabilities, caps.withoutReference, caps.seed, caps.canGenerateWithSteps, let seed = Int64(seed), !caps.caption || !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let parameters = IrodoriVoiceGenerationParameters(caption: caps.caption ? caption : "", text: sampleText, seed: seed,
            steps: Int64(caps.fixedSteps ?? steps), speed: caps.speed == nil ? nil : 1, captionWeight: caps.captionWeight == nil ? nil : captionWeight)
        if IrodoriRuntime.isCPUOnlyPlaybackDevice {
            return (try? IrodoriRuntime.validateSE2CaptionParameters(parameters, pddSteps: caps.fixedSteps)) != nil
        }
        return (try? parameters.validate()) != nil
    }
    var canRegister: Bool { !busy && candidate != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var canConfirm: Bool { !busy && !confirmationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && confirmationText.count <= 80 }
    func makeCatalogModel() -> IrodoriRemoteCatalogModel {
        #if DEBUG && targetEnvironment(simulator)
        if #available(iOS 16, *), ProcessInfo.processInfo.arguments.contains("-IrodoriCatalogAccessibilityTesting") {
            return IrodoriVoiceRegistrationUITestFixture.accessibilityCatalogModel(store:store,realmProvider:realmProvider)
        }
        if #available(iOS 16, *), ProcessInfo.processInfo.arguments.contains("-IrodoriCatalogMissingUITesting") {
            return IrodoriVoiceRegistrationUITestFixture.missingCatalogModel(store:store,realmProvider:realmProvider)
        }
        #endif
        return IrodoriRemoteCatalogModel(store: store, realmProvider: realmProvider)
    }
    func newDraft() -> IrodoriVoiceRegistrationModel {
        let model = IrodoriVoiceRegistrationModel(speakerID: speakerID, backend: backend, store: store,
            realmProvider: realmProvider, isForeground: isForeground)
        model.confirmationText = confirmationText
        return model
    }
    func pauseDraft() {
        if adopting {
            if convertingVoice { cancelVoiceConversion() }
            stopAudio(); return
        }
        preparationSerial &+= 1
        preserveMediaOnCancellation = true
        loading?.cancel()
        stopLibraryAudition()
    }
    private func receivedLibraryChange() { if !batchWorking { reload() } }
    func activate(restoringGenerationInputs: Bool = false) {
        if restoringGenerationInputs, !loadedGenerationInputs {
            loadedGenerationInputs = true
            if let saved = Self.lastGenerationInputs {
                caption = saved.caption
                sampleText = saved.sampleText
                seed = saved.seed
            }
        }
        closed = false
        if libraryChanges.isEmpty, let realm = try? realmProvider() {
            libraryChanges = [realm.objects(RealmIrodoriVoiceAsset.self).observe { [weak self] change in
                if case .update = change { Task { @MainActor [weak self] in self?.receivedLibraryChange() } }
            }, realm.objects(RealmSpeakerSetting.self).observe { [weak self] change in
                if case .update = change { Task { @MainActor [weak self] in self?.receivedLibraryChange() } }
            }]
        }
        reload()
        loading?.cancel()
        loading = Task { [weak self] in
            guard let self else { return }
            do {
                let selectedModel = IrodoriConfiguration.current.model
                let value = try await backend.capabilities()
                guard !Task.isCancelled, !closed else { return }
                let id = value.generationModelID ?? selectedModel
                let first = capabilities != value || generationModelID != id
                if first && restoringGenerationInputs { rememberGenerationSteps() }
                generationModelID = id
                capabilities = value
                needsModelSetup = false
                if first {
                    resetGenerationDefaults()
                    if restoringGenerationInputs {
                        if value.steps, let steps = Self.generationStepsByModel[id] {
                            self.steps = IrodoriRuntime.isCPUOnlyPlaybackDevice ? min(40, max(8, steps)) : steps
                        }
                        if let option = value.captionWeight, let weight = Self.lastGenerationInputs?.captionWeight {
                            captionWeight = min(option.maximum, max(option.minimum, weight))
                        }
                    }
                }
                if value.requiresDifferentModelForVoiceDesign {
                    capabilityMessage = NSLocalizedString(IrodoriRuntime.isCPUOnlyPlaybackDevice
                        ? "IrodoriSE2NeedsVoiceDesignModel" : "IrodoriV5MF_VoiceDesignUnavailable", comment: "")
                } else {
                    capabilityMessage = value.withoutReference ? "" : NSLocalizedString("IrodoriL10n_This_model_does_not_support_generation_without_reference_audio_Regis", value: "This model does not support generation without reference audio. Register from a file.", comment: "Irodori and AI interface")
                }
            } catch { if !Task.isCancelled, !closed { capabilityMessage = error.localizedDescription; capabilities = nil; needsModelSetup = true } }
        }
    }
    func reload() {
        guard !closed else { return }
        do {
            let realm = try realmProvider(); realm.refresh()
            selectedID = speakerID.flatMap { realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: $0)?.voiceIdentifier } ?? ""
            let labels = RealmSpeakerSetting.selectionLabels(realm: realm)
            var references: [String: [IrodoriLinkedSpeaker]] = [:]
            for setting in realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND type = %@", "IRODORI").sorted(by: RealmSpeakerSetting.displayPrecedes) {
                references[setting.voiceIdentifier, default: []].append(.init(id: setting.name, name: labels[setting.name] ?? setting.displayTitle))
            }
            speakerReferences = references
            try store.reconcileDeletions(realm: realm)
            let hidden = try store.libraryTrashIDs()
            let used = Set(realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").map(\.voiceIdentifier))
            usedVoiceIDs = used
            let records = Array(realm.objects(RealmIrodoriVoiceAsset.self).filter("isDeleted = false OR id = %@", selectedID)).map { ($0.id, $0.displayName) }
            let config = IrodoriConfiguration.current
            let selected = selectedID
            let configuration = realm.configuration
            let store = store
            rowsLoading?.cancel()
            rowsLoading = Task { [weak self] in
                let values = await Task.detached(priority: .utility) { () -> [IrodoriVoiceAssetRow] in
                    guard let realm = try? Realm(configuration: configuration) else { return [] }
                    store.refresh(realm: realm)
                    return records.map { IrodoriVoiceAssetRow(id: $0.0, name: $0.1, state: store.state(voiceIdentifier: $0.0, configuration: config)) }.sorted {
                        if ($0.id == selected) != ($1.id == selected) { return $0.id == selected }
                        if ($0.state == .ready) != ($1.state == .ready) { return $0.state == .ready }
                        return $0.name < $1.name
                    }
                }.value
                guard let self, !closed, !Task.isCancelled else { return }
                rows = values.filter { !hidden.contains($0.id) || used.contains($0.id) }
                trashedRows = values.filter { hidden.contains($0.id) && !used.contains($0.id) }
            }
        } catch { reportLibraryError(error) }
    }
    func choose(_ row: IrodoriVoiceAssetRow) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard let speakerID else { return }
        guard !closed, !busy, row.state == .ready else { libraryError = row.status; return }
        do { try store.assign(realm: realmProvider(), speakerID: speakerID, assetID: row.id); selectedID = row.id; status = NSLocalizedString("IrodoriL10n_Voice_selected", value: "Voice selected", comment: "Irodori and AI interface") }
        catch { reportLibraryError(error) }
    }
    func canCreateSpeaker(_ row: IrodoriVoiceAssetRow) -> Bool {
        StorefrontFeaturePolicy.allowsOptionalFeatures && !closed && !busy && !playing && !creatingSpeaker && rows.contains { $0.id == row.id && $0.state == .ready }
    }
    @discardableResult func createSpeaker(_ row: IrodoriVoiceAssetRow, displayName: String, requestID: UUID) -> String? {
        guard !closed else { return nil }
        if let completed = speakerCreationRequests[requestID] { return completed }
        guard canCreateSpeaker(row) else { status = NSLocalizedString("IrodoriSpeaker_Unavailable", comment: ""); return nil }
        creatingSpeaker = true; defer { creatingSpeaker = false }
        do {
            let id = try store.createSpeaker(realm: realmProvider(), assetID: row.id, displayName: displayName)
            speakerCreationRequests[requestID] = id
            reload(); status = NSLocalizedString("IrodoriSpeaker_Created", comment: "")
            return id
        } catch let failure as RealmSpeakerSetting.NameFailure {
            switch failure {
            case .empty: status = NSLocalizedString("IrodoriSpeaker_EmptyName", comment: "")
            case .duplicate: status = NSLocalizedString("IrodoriSpeaker_DuplicateName", comment: "")
            default: status = failure.localizedDescription
            }
            return nil
        } catch { reload(); status = error.localizedDescription; return nil }
    }
    @discardableResult func rename(id: String, to name: String) -> Bool {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !closed, !busy else { status = NSLocalizedString("IrodoriVoice_CannotSave", comment: ""); return false }
        guard !value.isEmpty else { status = NSLocalizedString("IrodoriVoice_NameRequired", comment: ""); return false }
        do { try store.rename(realm: realmProvider(), id: id, displayName: value); reload(); status = NSLocalizedString("IrodoriL10n_Name_changed_Voice_assignments_are_unchanged", value: "Name changed. Voice assignments are unchanged.", comment: "Irodori and AI interface"); return true }
        catch { status = error.localizedDescription; return false }
    }
    func prepare(source: URL? = nil) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy else { return }
        preserveMediaOnCancellation = false
        let generation: IrodoriVoiceGenerationParameters?
        if source == nil {
            guard canGenerate else { libraryError = NSLocalizedString("IrodoriVoice_CheckFields", comment: ""); return }
            guard let caps = capabilities, caps.withoutReference, caps.seed, caps.canGenerateWithSteps, let seed = Int64(seed) else { status = NSLocalizedString("IrodoriL10n_Check_this_model_s_generation_options_and_seed", value: "Check this model's generation options and seed.", comment: "Irodori and AI interface"); return }
            generation = .init(caption: caps.caption ? caption : "", text: sampleText, seed: seed, steps: Int64(caps.fixedSteps ?? steps), speed: caps.speed == nil ? nil : 1.0, captionWeight: caps.captionWeight == nil ? nil : captionWeight)
            do { try generation!.validate() } catch { reportLibraryError(error); return }
        } else { generation = nil }
        if let source { name = IrodoriMediaImporter.proposedName(source) }
        discardMedia()
        stopAudio(); busy = true; status = source == nil ? NSLocalizedString("IrodoriL10n_Generating_reference_audio", value: "Generating reference audio…", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Preparing_voice_file", value: "Preparing voice file…", comment: "Irodori and AI interface")
        preparationSerial &+= 1
        let serial = preparationSerial
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriVoiceCandidate-" + UUID().uuidString)
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; work = nil; if candidate?.directory != directory { try? FileManager.default.removeItem(at: directory) }; if closed { discard(); discardMedia() } }
            do {
                let result = try await backend.prepare(source: source, generation: generation, directory: directory)
                if Task.isCancelled || closed || serial != preparationSerial { try? FileManager.default.removeItem(at: result.directory); status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface"); return }
                discard(); candidate = result; status = NSLocalizedString("IrodoriL10n_A_voice_candidate_is_ready_Preview_it_and_choose_a_name", value: "A voice candidate is ready. Preview it and choose a name.", comment: "Irodori and AI interface")
                if source == nil, isForeground(), serial == preparationSerial,
                   !closed, !Task.isCancelled, let audio = result.audition {
                    try play(Data(contentsOf: audio))
                }
            } catch { if serial == preparationSerial, !closed { if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface") } else { reportLibraryError(error) } } }
        }
    }
    func inspectMedia(source: URL) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy else { return }
        preserveMediaOnCancellation = false
        if IrodoriVoiceAssetStore.isVoiceArchive(source) { importSharedVoice(source); return }
        if source.pathExtension.lowercased() == "zip" { status = NSLocalizedString("IrodoriShare_DedicatedRequired", comment: ""); return }
        if source.pathExtension.lowercased() == "gguf" { prepare(source: source); return }
        stopAudio(); discard(); discardMedia(); busy = true; status = NSLocalizedString("IrodoriL10n_Checking_audio", value: "Checking audio…", comment: "Irodori and AI interface")
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; work = nil; if closed || (Task.isCancelled && !preserveMediaOnCancellation) { discardMedia() } }
            do {
                let value = try await IrodoriMediaImporter.inspect(source: source)
                guard !closed, !Task.isCancelled else { try? FileManager.default.removeItem(at: value.directory); return }
                media = value; name = value.name; mediaStart = 0; mediaEnd = min(value.duration, 30); committedMediaRange = (mediaStart, mediaEnd); previousMediaRange = nil
                status = NSLocalizedString("IrodoriL10n_Choose_a_range_to_use_and_preview_it", value: "Choose a range to use and preview it.", comment: "Irodori and AI interface")
            } catch { if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface") } else { reportLibraryError(error) } }
        }
    }
    private func renderMedia(_ input: IrodoriMediaInput, start: Double, end: Double, destination: URL) async throws {
        let task = Task.detached(priority: .utility) { try IrodoriMediaImporter.extract(input, start: start, end: end, destination: destination) }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    func previewMedia() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy, let media else { return }
        preserveMediaOnCancellation = false
        do { try IrodoriMediaImporter.validate(start: mediaStart, end: mediaEnd, duration: media.duration) }
        catch { reportLibraryError(error); return }
        let start = mediaStart, end = mediaEnd
        let output = media.directory.appendingPathComponent(UUID().uuidString + ".wav")
        stopAudio(); busy = true; status = NSLocalizedString("IrodoriL10n_Preparing_selected_range", value: "Preparing selected range…", comment: "Irodori and AI interface")
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; work = nil; try? FileManager.default.removeItem(at: output); if closed || (Task.isCancelled && !preserveMediaOnCancellation) { discardMedia() } }
            do {
                try await renderMedia(media, start: start, end: end, destination: output)
                try Task.checkCancellation(); guard !closed else { return }
                try play(Data(contentsOf: output))
                previewStart = start; previewEnd = end; mediaPosition = start
            } catch { stopAudio(); if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface") } else { reportLibraryError(error) } }
        }
    }
    func prepareMedia() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy, let media else { return }
        preserveMediaOnCancellation = false
        do { try IrodoriMediaImporter.validate(start: mediaStart, end: mediaEnd, duration: media.duration) }
        catch { reportLibraryError(error); return }
        let start = mediaStart, end = mediaEnd
        let output = media.directory.appendingPathComponent(UUID().uuidString + ".wav")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriVoiceCandidate-" + UUID().uuidString)
        stopAudio(); discard(); busy = true; status = NSLocalizedString("IrodoriL10n_Creating_voice_from_selected_range", value: "Creating voice from selected range…", comment: "Irodori and AI interface")
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; work = nil; try? FileManager.default.removeItem(at: output); if candidate?.directory != directory { try? FileManager.default.removeItem(at: directory) }; if closed || (Task.isCancelled && !preserveMediaOnCancellation) { discardMedia() } }
            do {
                try await renderMedia(media, start: start, end: end, destination: output)
                let result = try await backend.prepare(source: output, generation: nil, directory: directory)
                guard !closed, !Task.isCancelled else { try? FileManager.default.removeItem(at: result.directory); return }
                candidate = result; discardMedia(); status = NSLocalizedString("IrodoriL10n_A_voice_candidate_is_ready_Preview_it_and_choose_a_name", value: "A voice candidate is ready. Preview it and choose a name.", comment: "Irodori and AI interface")
            } catch { if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface") } else { reportLibraryError(error) } }
        }
    }
    private func discardMedia() { if let media { try? FileManager.default.removeItem(at: media.directory) }; media = nil; previousMediaRange = nil; committedMediaRange = (0, 0) }
    private func play(_ data: Data) throws {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try AVAudioSession.sharedInstance().setActive(true); ownsAudioSession = true
        lastPlaybackSHA256 = IrodoriVoiceAssetStore.digest(data)
        player = try AVAudioPlayer(data: data); player?.delegate = self; playing = player?.play() ?? false
        guard playing else {
            stopAudio()
            throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_start_preview", value: "Could not start preview", comment: "Irodori and AI interface"))
        }
        status = NSLocalizedString("IrodoriL10n_Previewing", value: "Previewing", comment: "Irodori and AI interface")
    }
    private func encodedCandidate(_ draft: IrodoriPreparedVoice) async throws -> IrodoriPreparedVoice {
        guard draft.needsVoiceEncoding else { return draft }
        convertingVoice = true
        status = NSLocalizedString("IrodoriVoice_EncodingTitle", comment: "")
        defer { convertingVoice = false; cancellingVoiceConversion = false }
        let result = try await backend.finishVoiceEncoding(draft)
        try Task.checkCancellation()
        guard !closed, candidate?.directory == draft.directory else { throw CancellationError() }
        guard !result.needsVoiceEncoding else { throw IrodoriAssetFailure(code: "format") }
        candidate = result
        return result
    }

    func cancelVoiceConversion() {
        guard convertingVoice, !cancellingVoiceConversion else { return }
        cancellingVoiceConversion = true
        status = NSLocalizedString("IrodoriL10n_Cancelling", value: "Cancelling…", comment: "Irodori and AI interface")
        work?.cancel()
        backend.cancel()
    }

    func audition(row: IrodoriVoiceAssetRow? = nil) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy else { return }
        if let row, !canAudition(row) || auditioningVoiceID != nil { return }
        if let row, row.state != .ready { libraryError = row.status; return }
        guard row != nil || candidate != nil else { return }
        stopAudio(); busy = true; status = NSLocalizedString("IrodoriL10n_Preparing_preview_audio", value: "Preparing preview audio…", comment: "Irodori and AI interface")
        let draft = row == nil ? candidate : nil
        let identifier = row?.id
        auditioningVoiceID = identifier
        let text = confirmationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 80 else {
            busy = false; stopAudio()
            let message = NSLocalizedString("IrodoriL10n_Enter_1_80_characters_for_preview_text", value: "Enter 1–80 characters for preview text.", comment: "Irodori and AI interface")
            libraryError = message
            return
        }
        work = Task { [weak self] in
            guard let self else { return }
            defer { busy = false; work = nil; if closed { discard(); discardMedia() } }
            do {
                auditionLease = try store.beginUse(identifier)
                let voice: URL?
                if let draft { voice = try await encodedCandidate(draft).voice } else { voice = nil }
                status = NSLocalizedString("IrodoriL10n_Preparing_preview_audio", value: "Preparing preview audio…", comment: "Irodori and AI interface")
                let data = try await backend.audition(voice: voice, identifier: identifier, text: text)
                try Task.checkCancellation(); guard !closed else { return }
                try play(data)
            } catch {
                stopAudio()
                if row != nil { reportLibraryError(error) }
                else if Task.isCancelled || error is CancellationError { status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface") }
                else { reportLibraryError(error) }
            }
        }
    }
    func adopt() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        guard !closed, !busy, let candidate else { return }
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else { libraryError = NSLocalizedString("IrodoriL10n_Enter_a_voice_name", value: "Enter a voice name.", comment: "Irodori and AI interface"); return }
        do {
            let configuration = try realmProvider().configuration
            let store = store
            stopAudio(); busy = true; adopting = true; status = NSLocalizedString("IrodoriL10n_Saving_voice", value: "Saving voice…", comment: "Irodori and AI interface")
            work = Task { [weak self] in
                guard let self else { return }
                defer { busy = false; adopting = false; work = nil; if closed { discard(); discardMedia() } }
                do {
                    let ready = try await encodedCandidate(candidate)
                    try Task.checkCancellation()
                    status = NSLocalizedString("IrodoriL10n_Saving_voice", value: "Saving voice…", comment: "Irodori and AI interface")
                    let id = try await Task.detached(priority: .utility) {
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        let realm = try Realm(configuration: configuration)
                        return try store.create(realm: realm, displayName: displayName, voice: ready.voice, originalPackage: ready.originalPackage, generationRecipe: ready.generationRecipe)
                    }.value
                    lastRegisteredID = id; discard(); reload(); status = NSLocalizedString("IrodoriVoice_Registered", comment: "")
                } catch is CancellationError {
                    status = NSLocalizedString("IrodoriL10n_Cancelled", value: "Cancelled", comment: "Irodori and AI interface")
                } catch { reportLibraryError(error) }
            }
        } catch { reportLibraryError(error) }
    }
    func cancel() {
        preserveMediaOnCancellation = false
        preparationSerial &+= 1
        stopAudio()
        if convertingVoice { cancelVoiceConversion(); return }
        guard !adopting else { return }
        if let work { work.cancel(); if !archiveWork { backend.cancel() }; status = NSLocalizedString("IrodoriL10n_Cancelling", value: "Cancelling…", comment: "Irodori and AI interface") }
        else { discard(); discardMedia(); status = NSLocalizedString("IrodoriL10n_Candidate_cancelled", value: "Candidate cancelled", comment: "Irodori and AI interface") }
    }
    func close() { closed = true; libraryChanges.forEach { $0.invalidate() }; libraryChanges = []; loading?.cancel(); rowsLoading?.cancel(); cancel(); if !busy { discard(); discardMedia() } }
    func stopLibraryAudition() { if busy && !adopting { work?.cancel(); if !archiveWork { backend.cancel() } }; stopAudio() }
    func stopAudio(preservePosition: Bool = false) {
        updateMediaPosition()
        if !preservePosition { mediaPosition = nil }
        previewStart = nil; mediaPaused = false
        player?.stop(); player = nil; playing = false; auditionLease = nil; auditioningVoiceID = nil
        if ownsAudioSession { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation); ownsAudioSession = false }
    }
    private func discard() { if let candidate { try? FileManager.default.removeItem(at: candidate.directory) }; candidate = nil }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, let current = self.player, current === player else { return }
            let end = self.previewStart == nil ? nil : self.previewEnd
            self.stopAudio(preservePosition: true)
            if let end { self.mediaPosition = end }
            self.status = flag ? NSLocalizedString("IrodoriL10n_Preview_finished", value: "Preview finished", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Preview_stopped", value: "Preview stopped", comment: "Irodori and AI interface")
        }
    }
}

// Keep partial edits (empty, trailing decimal point) separate from number formatting.
// Invalid input reaches the existing range validator as NaN, rather than silently using an old boundary.
@available(iOS 16, *)
private struct IrodoriRangeNumberField: View {
    let title: String
    @Binding var value: Double
    let identifier: String
    @State private var text = ""
    private func parsed(_ text: String) -> Double? { Double(text.replacingOccurrences(of: ",", with: ".")) }
    var body: some View {
        TextField(title, text: Binding(get: { text }, set: { text = $0; value = parsed($0) ?? .nan }))
            .keyboardType(.decimalPad).accessibilityIdentifier(identifier)
            .onAppear { text = value.isFinite ? String(value) : "" }
            .onChange(of: value) { number in
                if number.isFinite, parsed(text) != number { text = String(number) }
            }
    }
}

@available(iOS 16, *)
struct IrodoriVoiceSelectionView: View {
    @StateObject var model: IrodoriVoiceRegistrationModel
    var onChoose: () -> Void
    var onCreate: (IrodoriVoiceCreationMode) -> Void
    var body: some View {
        IrodoriVoiceLibraryView(onChoose: onChoose, onCreate: onCreate, model: model, showsCloseButton: false)
            .onAppear { model.activate() }
            .onDisappear { model.close() }
    }
}

@MainActor
final class IrodoriCreatorDrafts: ObservableObject {
    let generation: IrodoriVoiceRegistrationModel
    let file: IrodoriVoiceRegistrationModel
    init(generation: IrodoriVoiceRegistrationModel, file: IrodoriVoiceRegistrationModel? = nil) {
        self.generation = generation; self.file = file ?? generation.newDraft()
    }
    deinit {
        let generation = generation; let file = file
        Task { @MainActor in generation.close(); file.close() }
    }
}

@available(iOS 16, *)
struct IrodoriVoiceRegistrationView: View {
    @StateObject private var drafts: IrodoriCreatorDrafts
    var initialMode: IrodoriVoiceCreationMode? = nil
    init(speakerID: String? = nil, initialMode: IrodoriVoiceCreationMode? = nil, confirmationText: String? = nil) {
        self.initialMode = initialMode
        let model = IrodoriVoiceRegistrationModel(speakerID: speakerID)
        if let confirmationText { model.confirmationText = confirmationText }
        _drafts = StateObject(wrappedValue: IrodoriCreatorDrafts(generation: model))
    }
    init(model: IrodoriVoiceRegistrationModel, importingModel: IrodoriVoiceRegistrationModel? = nil, initialMode: IrodoriVoiceCreationMode? = nil, confirmationText: String? = nil) {
        self.initialMode = initialMode
        if let confirmationText { model.confirmationText = confirmationText; importingModel?.confirmationText = confirmationText }
        _drafts = StateObject(wrappedValue: IrodoriCreatorDrafts(generation: model, file: importingModel))
    }
    var body: some View {
        if let initialMode { IrodoriVoiceCreationScreen(model: initialMode == .generation ? drafts.generation : drafts.file, mode: initialMode) }
        else { IrodoriVoiceMethodChooser(generation: drafts.generation, file: drafts.file) }
    }
}

@available(iOS 16, *)
private struct IrodoriVoiceMethodChooser: View {
    @ObservedObject var generation: IrodoriVoiceRegistrationModel
    @ObservedObject var file: IrodoriVoiceRegistrationModel
    var body: some View {
        Form {
            Section("IrodoriVoice_ChooseMethod") {
                NavigationLink { IrodoriVoiceCreationScreen(model: generation, mode: .generation) } label: {
                    Label("IrodoriVoice_GenerationMethod", systemImage: "waveform")
                }.accessibilityIdentifier("IrodoriStartGeneration")
                NavigationLink { IrodoriVoiceCreationScreen(model: file, mode: .file) } label: {
                    Label("IrodoriVoice_FileMethod", systemImage: "doc.badge.plus")
                }.accessibilityIdentifier("IrodoriStartFileImport")
            }.disabled(generation.busy || file.busy)
            Section { Text("IrodoriVoice_MethodHelp").fixedSize(horizontal: false, vertical: true) }
            if generation.busy || file.busy { Section { ProgressView("IrodoriVoice_WaitForPreviousWork") } }
        }
        .navigationTitle(NSLocalizedString("IrodoriL10n_Create_or_import_voice", value: "Create or import voice", comment: "Irodori and AI interface"))
        .onAppear { generation.reload(); file.reload() }
    }
}

enum IrodoriVoiceCreationMode {
    case generation, file
    var title: LocalizedStringKey { self == .generation ? "IrodoriVoice_GenerationMethod" : "IrodoriVoice_FileMethod" }
}

@available(iOS 16, *)
private struct IrodoriVoiceCreationScreen: View {

    @ObservedObject var model: IrodoriVoiceRegistrationModel
    let mode: IrodoriVoiceCreationMode
    @State private var importing = false
    @State private var browsing = false
    private enum InputField: Hashable { case caption, sample, seed, confirmation, name }
    @FocusState private var focusedInput: InputField?
    private func dismissKeyboard() {
        focusedInput = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
    var body: some View {
        ScrollViewReader { scroll in
            Form {
                if model.needsModelSetup {
                    Section {
                        Label("IrodoriVoice_ModelSetupTitle", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
                        Text("IrodoriVoice_ModelSetupHelp").fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("IrodoriModelSetupNotice")
                        TabSafeNavigationLink { IrodoriSettingsView() } label: {
                            Label("IrodoriVoice_CheckModel", systemImage: "arrow.down.circle").foregroundColor(.accentColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }.accessibilityIdentifier("IrodoriModelSetupLink")
                    }.id("modelSetup")
                }
                Section {
                    Text(mode == .generation ? "IrodoriVoice_GenerationIntroduction" : "IrodoriVoice_FileIntroduction").fixedSize(horizontal: false, vertical: true)
                    if IrodoriConfiguration.isRegistrationUITesting { Text(NSLocalizedString("IrodoriL10n_Artificial_audio_for_UI_testing_Native_generation_is_tested_separate", value: "Artificial audio for UI testing. Native generation is tested separately.", comment: "Irodori and AI interface")).font(.caption) }
                    if !model.status.isEmpty { Text(model.status).accessibilityIdentifier("IrodoriVoiceStatus") }
                    if model.lastRegisteredID != nil { Button("IrodoriVoice_ViewLibrary") { dismissKeyboard(); browsing = true }.accessibilityIdentifier("IrodoriViewRegisteredVoices") }
                }.id("status")
                if !model.needsModelSetup {
                    Section { TabSafeNavigationLink(LocalizedStringKey("IrodoriVoice_CheckModel")) { IrodoriSettingsView() }.accessibilityIdentifier("IrodoriModelSetupLink") }
                }
                if mode == .generation {
                    if model.capabilities?.requiresDifferentModelForVoiceDesign == true {
                        Section {
                            Text(model.capabilityMessage).fixedSize(horizontal: false, vertical: true)
                            TabSafeNavigationLink { IrodoriModelCatalogView() } label: {
                                Label("IrodoriUI_GetModels", systemImage: "arrow.down.circle")
                            }
                        }
                    } else {
                        generationSection
                    }
                } else {
                    Section("IrodoriVoice_FileMethod") {
                        Button("IrodoriVoice_ChooseImportFile") { dismissKeyboard(); model.stopAudio(); importing = true }
                            .buttonStyle(.borderedProminent).disabled(model.busy).accessibilityIdentifier("IrodoriImportVoice")
                        Text("IrodoriVoice_FileKindsHelp").font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    if let media = model.media { mediaSection(media).id("media") }
                }
                // Appending the candidate below the controls keeps repeat generation at its input position.
                if model.candidate != nil { candidateSection.id("candidate") }

            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.needsModelSetup) { value in if value { scroll.scrollTo("modelSetup", anchor: .top) } }
            .onChange(of: model.selectedID) { _ in withAnimation { scroll.scrollTo("status", anchor: .top) } }
            .onChange(of: model.media?.directory) { value in if value != nil { withAnimation { scroll.scrollTo("media", anchor: .top) } } }
        }
        .safeAreaInset(edge: .bottom) {
            if model.busy || model.playing {
                HStack {
                    if model.busy { ProgressView(model.adopting ? NSLocalizedString("IrodoriL10n_Saving", value: "Saving…", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Preparing", value: "Preparing…", comment: "Irodori and AI interface")) }
                    Spacer()
                    if model.busy && !model.adopting { Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")) { model.cancel() }.accessibilityIdentifier("IrodoriCancelWork") }
                    if model.playing { Button(NSLocalizedString("IrodoriL10n_Stop_preview", value: "Stop preview", comment: "Irodori and AI interface")) { model.stopAudio() } }
                }.padding().background(.bar)
            }
        }
        .onReceive(Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()) { _ in model.updateMediaPosition() }
        .navigationTitle(Text(mode.title))
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { dismissKeyboard() } label: { Image(systemName: "keyboard.chevron.compact.down") }
                    .accessibilityLabel(Text("IrodoriVoice_DismissKeyboard")).accessibilityIdentifier("IrodoriDismissKeyboard")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("IrodoriVoice_DismissKeyboard") { dismissKeyboard() }.accessibilityIdentifier("IrodoriKeyboardDone")
            }
        }
        .navigationBarBackButtonHidden(model.adopting || model.convertingVoice)
        .accessibilityHidden(model.convertingVoice)
        .overlay {
            if model.convertingVoice {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(model.status).font(.headline)
                        Text("IrodoriVoice_EncodingHelp").font(.subheadline)
                        Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")) {
                            model.cancelVoiceConversion()
                        }.disabled(model.cancellingVoiceConversion)
                        .accessibilityIdentifier("IrodoriCancelVoiceEncoding")
                    }
                    .multilineTextAlignment(.center)
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(24)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("IrodoriVoiceEncodingProgress")
                }
            }
        }
        .onAppear { model.activate(restoringGenerationInputs: mode == .generation) }
        .onDisappear {
            dismissKeyboard()
            if mode == .generation { model.rememberGenerationInputs() }
            if !importing && !browsing { model.pauseDraft() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in if !importing { model.pauseDraft() } }
        .onReceive(NotificationCenter.default.publisher(for: StorefrontFeaturePolicy.changed)) { _ in
            if StorefrontFeaturePolicy.isRestricted { model.pauseDraft() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie, IrodoriVoiceAssetStore.voiceFileContentType, IrodoriVoiceAssetStore.archiveContentType]) { result in
            switch result { case .success(let url): model.inspectMedia(source: url); case .failure(let error): model.reportLibraryError(error) }
        }
        .sheet(isPresented: $browsing) { NavigationStack { IrodoriVoiceLibraryView(model: model) } }
        .modifier(IrodoriVoiceLibraryErrorAlert(model: model, enabled: !browsing && !importing))
    }
    @ViewBuilder private func outlinedInput(_ label: LocalizedStringKey, text: Binding<String>, field: InputField, id: String) -> some View {
        if field == .name {
            IrodoriSingleLineInput(text: text, label: NSLocalizedString("IrodoriVoice_NameLabel", comment: ""), identifier: id)
                .frame(height: max(34, UIFont.preferredFont(forTextStyle: .body).lineHeight + 14))
        } else {
            TextField(label, text: text, axis: .vertical).lineLimit(1...6)
                .focused($focusedInput, equals: field).accessibilityIdentifier(id).accessibilityLabel(Text(label))
                .padding(.leading, 8).padding(.trailing, 34).padding(.vertical, 6)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.5), lineWidth: 1))
                .overlay(alignment: .topTrailing) {
                    if !text.wrappedValue.isEmpty {
                        Button { text.wrappedValue = ""; focusedInput = field } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(Color(uiColor: .secondaryLabel))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.borderless).offset(y: -4).accessibilityIdentifier(id + "Clear")
                            .accessibilityLabel(Text("IrodoriVoice_ClearField") + Text(" ") + Text(label))
                    }
                }
        }
    }
    private var candidateSection: some View {
        Section(NSLocalizedString("IrodoriL10n_Created_voice_candidate", value: "Created voice candidate", comment: "Irodori and AI interface")) {
            VStack(alignment: .leading, spacing: 6) {
                Text("IrodoriVoice_ConfirmationText").font(.subheadline)
                outlinedInput("IrodoriVoice_ConfirmationText", text: $model.confirmationText, field: .confirmation, id: "IrodoriConfirmationText")
                Text("IrodoriVoice_ConfirmationHelp").font(.caption)
            }
            Text("IrodoriVoice_CandidateHelp")
            if model.candidate?.needsVoiceEncoding == true {
                Text("IrodoriVoice_DeferredEncodingHelp").font(.caption)
            }
            if model.candidate?.audition != nil {
                Button(NSLocalizedString("IrodoriL10n_Preview_generated_or_imported_source_audio", value: "Preview generated or imported source audio", comment: "Irodori and AI interface")) { model.auditionSource() }.disabled(model.busy).accessibilityIdentifier("IrodoriAuditionSource")
                Text(NSLocalizedString("IrodoriL10n_Plays_the_source_audio_as_is_Check_speech_with_this_voice_generates", value: "Plays the source audio as is. “Check speech with this voice” generates new speech from the voice you will save, using the preview text.", comment: "Irodori and AI interface")).font(.caption)
            }
            Button(NSLocalizedString("IrodoriL10n_Check_speech_with_this_voice", value: "Check speech with this voice", comment: "Irodori and AI interface")) { dismissKeyboard(); model.audition() }.disabled(!model.canConfirm).accessibilityIdentifier("IrodoriAuditionCandidate")
            VStack(alignment: .leading, spacing: 6) {
                Text("IrodoriVoice_NameLabel").font(.subheadline)
                outlinedInput("IrodoriVoice_NameLabel", text: $model.name, field: .name, id: "IrodoriVoiceName")
            }
            Button("IrodoriVoice_Register") { dismissKeyboard(); model.adopt() }.disabled(!model.canRegister).accessibilityIdentifier("IrodoriAdoptVoice")
        }
    }
    private func mediaSection(_ media: IrodoriMediaInput) -> some View {
        Section(NSLocalizedString("IrodoriL10n_Audio_range_to_import", value: "Audio range to import", comment: "Irodori and AI interface")) {
            Text(media.name)
            Text(String(format: NSLocalizedString("IrodoriL10n_Total_2f_s_selected_2f_s", value: "Total %.2f s / selected %.2f s", comment: "Irodori and AI interface"), media.duration, max(0, model.mediaEnd - model.mediaStart))).font(.caption)
            HStack { Text(NSLocalizedString("IrodoriL10n_Start_seconds", value: "Start (seconds)", comment: "Irodori and AI interface")); IrodoriRangeNumberField(title: NSLocalizedString("IrodoriL10n_start", value: "start", comment: "Irodori and AI interface"), value: Binding(get: { model.mediaStart }, set: { model.mediaStart = $0; model.mediaRangeEdited() }), identifier: "IrodoriClipStart") }
            HStack { Text(NSLocalizedString("IrodoriL10n_End_seconds", value: "End (seconds)", comment: "Irodori and AI interface")); IrodoriRangeNumberField(title: NSLocalizedString("IrodoriL10n_end", value: "end", comment: "Irodori and AI interface"), value: Binding(get: { model.mediaEnd }, set: { model.mediaEnd = $0; model.mediaRangeEdited() }), identifier: "IrodoriClipEnd") }
            HStack {
                Button("IrodoriRange_Undo") { dismissKeyboard(); model.undoMediaRange() }.disabled(model.previousMediaRange == nil).accessibilityIdentifier("IrodoriRangeUndo")
                Button("IrodoriRange_All") { dismissKeyboard(); model.resetMediaRange() }.accessibilityIdentifier("IrodoriRangeAll")
            }.buttonStyle(.bordered)
            Text(NSLocalizedString("IrodoriL10n_Up_to_120_seconds_can_be_used_at_a_time_Only_the_selected_range_is_s", value: "Up to 120 seconds can be used at a time. Only the selected range is saved; the source file is not changed.", comment: "Irodori and AI interface")).font(.caption)
            Button(NSLocalizedString("IrodoriL10n_Preview_this_range", value: "Preview this range", comment: "Irodori and AI interface")) { dismissKeyboard(); model.previewMedia() }.disabled(model.busy).accessibilityIdentifier("IrodoriAuditionRange")
            if let position = model.mediaPosition {
                Text(String(format: NSLocalizedString("IrodoriL10n_Playback_position_from_start_of_source_audio_2f_s", value: "Playback position (from start of source audio): %.2f s", comment: "Irodori and AI interface"), position)).accessibilityIdentifier("IrodoriMediaPosition")
                if model.playing || model.mediaPaused {
                    Button(model.mediaPaused ? NSLocalizedString("IrodoriL10n_Resume_range_preview", value: "Resume range preview", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Pause_range_preview", value: "Pause range preview", comment: "Irodori and AI interface")) { model.pauseOrResumeMedia() }.accessibilityIdentifier("IrodoriPauseRange")
                }
                Button(NSLocalizedString("IrodoriL10n_Use_current_position_as_start", value: "Use current position as start", comment: "Irodori and AI interface")) { model.setMediaBoundary(start: true) }.accessibilityIdentifier("IrodoriMarkStart")
                Button(NSLocalizedString("IrodoriL10n_Use_current_position_as_end", value: "Use current position as end", comment: "Irodori and AI interface")) { model.setMediaBoundary(start: false) }.accessibilityIdentifier("IrodoriMarkEnd")
            }
            Text(NSLocalizedString("IrodoriL10n_Start_end_and_playback_position_are_measured_from_0_seconds_at_the_b", value: "Start, end, and playback position are measured from 0 seconds at the beginning of the source audio. Preview again after changing the range.", comment: "Irodori and AI interface")).font(.caption)
            Button(NSLocalizedString("IrodoriL10n_Create_voice_from_this_range", value: "Create voice from this range", comment: "Irodori and AI interface")) { dismissKeyboard(); model.prepareMedia() }.disabled(model.busy).accessibilityIdentifier("IrodoriPrepareRange")
            Button(NSLocalizedString("IrodoriL10n_Cancel_import", value: "Cancel import", comment: "Irodori and AI interface"), role: .destructive) { model.cancel() }.disabled(model.busy)
        }.disabled(model.busy)
    }
    private func generationValueLabel(_ title: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(value).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
    private var generationSection: some View {
        Section(NSLocalizedString("IrodoriL10n_Create_voice_from_description", value: "Create voice from description", comment: "Irodori and AI interface")) {
            if !model.capabilityMessage.isEmpty { Text(model.capabilityMessage).font(.caption) }
            if model.capabilities?.caption == true {
                VStack(alignment: .leading, spacing: 6) {
                    Text("IrodoriVoice_CaptionLabel").font(.subheadline)
                    outlinedInput("IrodoriVoice_CaptionLabel", text: $model.caption, field: .caption, id: "IrodoriGenerationCaption")
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("IrodoriVoice_GenerationTextLabel").font(.subheadline)
                outlinedInput("IrodoriVoice_GenerationTextLabel", text: $model.sampleText, field: .sample, id: "IrodoriSampleText")
            }
            if model.capabilities?.seed == true {
                HStack {
                    Text("seed").accessibilityHidden(true)
                    TextField("seed", text: $model.seed)
                        .focused($focusedInput, equals: .seed)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .accessibilityIdentifier("IrodoriGenerationSeed")
                    Stepper(onIncrement: { model.adjustSeed(1) }, onDecrement: { model.adjustSeed(-1) }) {
                        Text("seed")
                    }
                    .labelsHidden()
                    .accessibilityIdentifier("IrodoriSeedStepper")
                }
            }
            if model.capabilities?.steps == true {
                Stepper(value: $model.steps, in: IrodoriRuntime.isCPUOnlyPlaybackDevice ? 8...40 : 1...128) {
                    generationValueLabel("steps", value: String(model.steps))
                }
                .accessibilityIdentifier("IrodoriStepsStepper")
            }
            if let option = model.capabilities?.captionWeight {
                Stepper(value: $model.captionWeight, in: option.minimum...option.maximum, step: 0.25) {
                    generationValueLabel("IrodoriVoice_DescriptionStrength", value: model.captionWeight.formatted(.number.precision(.fractionLength(2))))
                }
            }
            Button(NSLocalizedString("IrodoriL10n_Reset_generation_settings_to_defaults", value: "Reset generation settings to defaults", comment: "Irodori and AI interface")) { model.resetGenerationDefaults() }
            Button("IrodoriVoice_GenerateAndPreview") { dismissKeyboard(); model.prepare() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canGenerate)
                .accessibilityIdentifier("IrodoriGenerateVoice")
        }.disabled(model.busy)
    }
}

// A voice name is one line: use UIKit's normal rounded field and native clear control.
private struct IrodoriSingleLineInput: UIViewRepresentable {
    @Binding var text: String
    let label: String
    let identifier: String
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeUIView(context: Context) -> UITextField {
        let field = UITextField(); field.borderStyle = .roundedRect; field.clearButtonMode = .always
        field.font = .preferredFont(forTextStyle: .body); field.adjustsFontForContentSizeCategory = true
        field.placeholder = label; field.accessibilityLabel = label; field.accessibilityIdentifier = identifier
        field.returnKeyType = .done; field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }
    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        if field.text != text { field.text = text }
    }
    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }
        func textFieldShouldClear(_ textField: UITextField) -> Bool { text.wrappedValue = ""; return true }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool { textField.resignFirstResponder(); return true }
    }
}

// A single inline search field does not present UISearchController over navigation controls.
// Closing its keyboard keeps both the query and the pushed/modal exit controls intact.
private struct IrodoriLibrarySearchField: UIViewRepresentable {
    @Binding var query: String
    func makeCoordinator() -> Coordinator { Coordinator(query: $query) }
    func makeUIView(context: Context) -> UISearchBar {
        let bar = UISearchBar(); bar.searchBarStyle = .minimal; bar.showsCancelButton = false
        bar.placeholder = NSLocalizedString("声の名前を検索", comment: "")
        bar.searchTextField.accessibilityIdentifier = "IrodoriLibrarySearch"
        bar.searchTextField.font = .preferredFont(forTextStyle: .body); bar.searchTextField.adjustsFontForContentSizeCategory = true
        bar.delegate = context.coordinator; context.coordinator.bar = bar
        bar.searchTextField.clearButtonMode = .never
        let clear = UIButton(type: .system); clear.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        clear.tintColor = .secondaryLabel; clear.frame.size = CGSize(width: 44, height: 44)
        clear.accessibilityIdentifier = "IrodoriLibraryClearSearch"; clear.accessibilityLabel = NSLocalizedString("IrodoriVoice_EndSearch", comment: "")
        clear.addTarget(context.coordinator, action: #selector(Coordinator.clearSearch), for: .touchUpInside)
        bar.searchTextField.rightView = clear
        return bar
    }
    func updateUIView(_ bar: UISearchBar, context: Context) {
        context.coordinator.query = $query
        if bar.text != query { bar.text = query }
        bar.searchTextField.rightViewMode = query.isEmpty ? .never : .always
    }
    final class Coordinator: NSObject, UISearchBarDelegate {
        weak var bar: UISearchBar?
        @objc func clearSearch() { query.wrappedValue = ""; bar?.text = ""; bar?.endEditing(true) }
        var query: Binding<String>
        init(query: Binding<String>) { self.query = query }
        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) { query.wrappedValue = searchText }
        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }
    }
}
private struct IrodoriLibraryKeyboardDismissal: UIViewRepresentable {
    func makeUIView(context: Context) -> TapView { TapView() }
    func updateUIView(_ uiView: TapView, context: Context) {}
    static func dismantleUIView(_ uiView: TapView, coordinator: ()) { uiView.detach() }
    final class TapView: UIView, UIGestureRecognizerDelegate {
        private weak var observedWindow: UIWindow?
        private var recognizer: UITapGestureRecognizer?
        func detach() { if let recognizer { observedWindow?.removeGestureRecognizer(recognizer) }; recognizer = nil; observedWindow = nil }
        override func didMoveToWindow() {
            super.didMoveToWindow(); detach(); guard let window else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped)); tap.cancelsTouchesInView = false; tap.delegate = self
            window.addGestureRecognizer(tap); recognizer = tap; observedWindow = window
        }
        @objc private func tapped() { observedWindow?.endEditing(true) }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view {
                if current is UITextField || current is UITextView || current is UISearchBar { return false }
                view = current.superview
            }
            return true
        }
    }
}

@available(iOS 16, *)
struct IrodoriVoiceLibraryView: View {
    var onChoose: (() -> Void)? = nil
    var onCreate: ((IrodoriVoiceCreationMode) -> Void)? = nil
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    var showsCloseButton = true
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var editing = false
    @State private var details: IrodoriVoiceAssetRow?
    @State private var detailExport: IrodoriVoiceAssetRow?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var deleting: IrodoriVoiceAssetRow?
    @State private var confirmingDelete = false
    @State private var exporting: IrodoriVoiceAssetRow?
    @State private var pendingExport: (IrodoriVoiceAssetRow, Bool)?
    @State private var selecting = false
    @State private var showingDuplicates = false
    @State private var showingBatchDelete = false
    @State private var confirmBatchDelete = false
    @State private var selectedVoices = Set<String>()
    @State private var batchRows: [IrodoriVoiceAssetRow] = []
    @State private var batchAction: IrodoriBatchAction?
    @State private var pendingBatchExport: ([IrodoriVoiceAssetRow], Bool)?
    private func bulkEligible(_ row: IrodoriVoiceAssetRow) -> Bool { [.ready, .incompatible, .modelMissing].contains(row.state) }
    private func toggleSelection(_ row: IrodoriVoiceAssetRow) {
        guard bulkEligible(row), !model.busy else { return }
        if selectedVoices.contains(row.id) { selectedVoices.remove(row.id) }
        else if selectedVoices.count < IrodoriVoiceAssetStore.maximumSharedVoices { selectedVoices.insert(row.id) }
    }
    private func beginBatch(_ action: IrodoriBatchAction) {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        batchRows = model.rows.filter { selectedVoices.contains($0.id) }
        model.batchResults = []; model.batchProgress = ""; batchAction = action
    }
    @ViewBuilder private func voiceRow(_ row: IrodoriVoiceAssetRow) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                voiceNameButton(row)
                HStack(spacing: 8) {
                    if editing { deleteVoiceButton(row) }
                    voiceRowActions(row)
                }
            }
        } else {
            HStack(spacing: 8) {
                if editing { deleteVoiceButton(row) }
                voiceNameButton(row)
                voiceRowActions(row)
            }
        }
    }
    private func deleteVoiceButton(_ row: IrodoriVoiceAssetRow) -> some View {
        Button { deleting = row; confirmingDelete = true } label: { Image(systemName: "minus.circle.fill").font(.system(size: 22)).foregroundStyle(model.canDelete(row) ? Color.red : Color.secondary).frame(width: 44, height: 44).contentShape(Rectangle()) }
            .accessibilityLabel(String(format: NSLocalizedString("IrodoriVoice_AccessibilityDeleteNamed", comment: "Delete control for a named voice"), row.name))
            .disabled(!model.canDelete(row))
            .accessibilityIdentifier("IrodoriTrash-" + row.id)
            .accessibilityHint(model.usedVoiceIDs.contains(row.id) ? NSLocalizedString("IrodoriDelete_InUse", comment: "") : "")
    }
    private func voiceNameButton(_ row: IrodoriVoiceAssetRow) -> some View {
        Button(action: {
            if selecting { toggleSelection(row) }
            else if model.isSelectionMode {
                if row.id != model.selectedID { model.choose(row) }
                if model.selectedID == row.id { if let onChoose { onChoose() } else { dismiss() } }
            } else { details = row }
        }) {
            HStack(spacing: 8) {
                VStack(alignment: .leading) {
                    Text(row.name).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    if row.state != .ready { Text(row.status).font(.caption).fixedSize(horizontal: false, vertical: true) }
                }
            }.contentShape(Rectangle())
        }.disabled(model.busy || (selecting ? !bulkEligible(row) : model.isSelectionMode && row.state != .ready))
            .accessibilityIdentifier((model.isSelectionMode ? "IrodoriSelect-" : "IrodoriManage-") + row.id)
            .accessibilityValue((selecting ? selectedVoices.contains(row.id) : model.isSelectionMode && row.id == model.selectedID) ? NSLocalizedString("SpeakerPicker_Selected", comment: "") : "")
            .layoutPriority(1)
    }
    @ViewBuilder private func voiceRowActions(_ row: IrodoriVoiceAssetRow) -> some View {
        Button {
            model.toggleAudition(row)
        } label: { Image(systemName: SpeakerAuditionAppearance.symbol(active: model.isAuditionActive(row))).font(.system(size: 22)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .disabled(selecting || !model.canAudition(row))
            .accessibilityLabel(Text(SpeakerAuditionAppearance.label(active: model.isAuditionActive(row), name: row.name)))
            .accessibilityValue(model.isAuditionActive(row) ? NSLocalizedString("SpeakerPicker_PreviewActive", comment: "") : "")
            .accessibilityIdentifier("IrodoriAudition-" + row.id)
        Button(action: { details = row }) { Image(systemName: "info.circle").font(.system(size: 22)).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle()) }
            .accessibilityLabel(String(format: NSLocalizedString("IrodoriVoice_AccessibilityDetailsNamed", comment: "Details control for a named voice"), row.name))
            .accessibilityIdentifier("IrodoriDetails-" + row.id).disabled(selecting || model.busy)
        if selecting {
            Image(systemName: selectedVoices.contains(row.id) ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint).frame(width: 24).accessibilityHidden(true)
        } else if model.isSelectionMode {
            if row.id == model.selectedID {
                Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.tint).frame(width: 20).accessibilityHidden(true)
            } else { Color.clear.frame(width: 20).accessibilityHidden(true) }
        }
    }
    var body: some View {
        List {
            if let onCreate, !selecting {
                Section(NSLocalizedString("IrodoriL10n_Add_voice", value: "Add voice", comment: "Irodori and AI interface")) {
                    TabSafeNavigationLink { IrodoriRemoteVoiceCatalogView(model: model.makeCatalogModel()) } label: { Text("IrodoriCatalog_Entry").foregroundStyle(Color.accentColor) }.accessibilityIdentifier("IrodoriCatalogEntry")
                    Button(action: { model.stopLibraryAudition(); onCreate(.generation) }) { Text("IrodoriVoice_GenerationMethod") }.accessibilityIdentifier("IrodoriStartGeneration")
                    Button(action: { model.stopLibraryAudition(); onCreate(.file) }) { Text("IrodoriVoice_FileMethod") }.accessibilityIdentifier("IrodoriStartFileImport")
                }
            }
            if !selecting { Section { Button("IrodoriDuplicate_Title") { model.stopLibraryAudition(); showingDuplicates = true }.disabled(model.busy).accessibilityIdentifier("IrodoriFindDuplicates") } }
            if model.isSelectionMode && !selecting {
                Section(NSLocalizedString("IrodoriL10n_Current_voice", value: "Current voice", comment: "Irodori and AI interface")) {
                    Text(model.currentVoice.name).accessibilityIdentifier("IrodoriLibraryCurrentVoice")
                    Button {
                        model.toggleAudition(model.currentVoice)
                    } label: {
                        Text(model.isAuditionActive(model.currentVoice)
                             ? LocalizedStringKey("SpeakerPicker_StopPreview")
                             : LocalizedStringKey("IrodoriL10n_Preview_current_voice"))
                    }
                    .disabled(!model.canAudition(model.currentVoice))
                    .accessibilityIdentifier("IrodoriLibraryAuditionCurrent")
                }
            }
            ForEach(model.filteredVoices(query)) { row in
                voiceRow(row)
                    .buttonStyle(.borderless)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            if !model.trashedRows.isEmpty && !selecting {
                Section(NSLocalizedString("IrodoriDelete_LegacyTitle", comment: "")) {
                    Text(NSLocalizedString("IrodoriDelete_LegacyExplanation", comment: "")).font(.caption)
                    ForEach(model.trashedRows.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { row in
                        VStack(alignment: .leading, spacing: 6) { Text(row.name); HStack { Button(NSLocalizedString("IrodoriDelete_Button", comment: ""), role: .destructive) { deleting = row; confirmingDelete = true }.disabled(model.busy || model.playing).accessibilityIdentifier("IrodoriPurgeLegacy-" + row.id); Button(NSLocalizedString("IrodoriDelete_RestoreLegacy", comment: "")) { model.setTrashed(row, false) }.disabled(model.busy).accessibilityIdentifier("IrodoriRestore-" + row.id) }.buttonStyle(.bordered) }
                    }
                }
            }
            if model.filteredVoices(query).isEmpty { Text(NSLocalizedString("IrodoriL10n_No_matching_voices", value: "No matching voices", comment: "Irodori and AI interface")) }
            if model.playing { Button(NSLocalizedString("IrodoriL10n_Stop_preview", value: "Stop preview", comment: "Irodori and AI interface")) { model.stopAudio() } }
        }
        .scrollDismissesKeyboard(.immediately)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("IrodoriVoiceImportCompleted"))) { _ in model.reload() }
        .onReceive(NotificationCenter.default.publisher(for: StorefrontFeaturePolicy.changed)) { _ in
            if StorefrontFeaturePolicy.isRestricted { model.stopLibraryAudition() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in model.reload() }
        .navigationTitle(model.isSelectionMode ? Text(NSLocalizedString("IrodoriL10n_Registered_voices", value: "Registered voices", comment: "Irodori and AI interface")) : Text("IrodoriVoice_ManagementTitle"))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            IrodoriLibrarySearchField(query: $query)
                .frame(height: max(44, UIFont.preferredFont(forTextStyle: .body).lineHeight + 16))
                .padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
        }
        .background(IrodoriLibraryKeyboardDismissal().allowsHitTesting(false).accessibilityHidden(true))
        .safeAreaInset(edge: .bottom) {
            if selecting || model.batchWorking {
                VStack {
                    if model.batchWorking {
                        HStack { ProgressView(); Text(model.batchProgress) }.accessibilityIdentifier("IrodoriBatchProgress")
                        Button("IrodoriBatch_CancelWork") { model.cancelBatch() }.accessibilityIdentifier("IrodoriBatchCancelWork")
                        Text("IrodoriBatch_CancelBoundary").font(.caption)
                    } else {
                    Text(String(selectedVoices.count) + " / " + String(IrodoriVoiceAssetStore.maximumSharedVoices)).font(.caption)
                        .accessibilityLabel(String(selectedVoices.count) + NSLocalizedString("IrodoriBatch_SelectedCount", comment: ""))
                    if dynamicTypeSize.isAccessibilitySize {
                        Menu {
                            Button("IrodoriBatch_AddSpeakers") { beginBatch(.speakers) }.accessibilityIdentifier("IrodoriBatchSpeakers")
                            Button("IrodoriBatch_Export") { beginBatch(.export) }.accessibilityIdentifier("IrodoriBatchExport")
                            Button(NSLocalizedString("IrodoriL10n_Delete_selected_voices", value: "Delete selected voices…", comment: "Irodori and AI interface"),role:.destructive){batchRows=model.rows.filter{selectedVoices.contains($0.id)};model.deletionResults=[:];showingBatchDelete=true}.accessibilityIdentifier("IrodoriBatchDelete")
                        } label: { Label("IrodoriBatch_Actions", systemImage: "ellipsis.circle") }
                            .buttonStyle(.bordered).accessibilityIdentifier("IrodoriBatchActions").accessibilityLabel(Text("IrodoriBatch_ActionsLabel"))
                            .disabled(model.busy || selectedVoices.isEmpty)
                    } else {
                        HStack {
                            Button("IrodoriBatch_AddSpeakers") { beginBatch(.speakers) }.accessibilityIdentifier("IrodoriBatchSpeakers")
                            Button("IrodoriBatch_Export") { beginBatch(.export) }.accessibilityIdentifier("IrodoriBatchExport")
                            Button(NSLocalizedString("IrodoriL10n_Delete_selected_voices", value: "Delete selected voices…", comment: "Irodori and AI interface"),role:.destructive){batchRows=model.rows.filter{selectedVoices.contains($0.id)};model.deletionResults=[:];showingBatchDelete=true}.accessibilityIdentifier("IrodoriBatchDelete")
                        }.buttonStyle(.bordered).disabled(model.busy || selectedVoices.isEmpty)
                    }
                    }
                }.frame(maxWidth: .infinity).padding(8).background(.bar)
            }
        }
        .toolbar {
            if showsCloseButton { ToolbarItem(placement: .cancellationAction) { Button(NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface")) { model.stopLibraryAudition(); if let onChoose { onChoose() } else { dismiss() } } } }
            ToolbarItemGroup(placement: .primaryAction) {
                if selecting {
                    Button(query.isEmpty ? "IrodoriBatch_All" : "IrodoriBatch_SearchResults") {
                        for row in model.filteredVoices(query).filter(bulkEligible) where selectedVoices.count < IrodoriVoiceAssetStore.maximumSharedVoices { selectedVoices.insert(row.id) }
                    }.disabled(model.busy).accessibilityIdentifier("IrodoriBatchSelectAll")
                } else {
                    Button(editing ? "IrodoriVoice_DoneEditing" : "IrodoriVoice_EditList") { editing.toggle() }.disabled(model.busy).accessibilityIdentifier("IrodoriEditVoices")
                }
                Button(selecting ? "IrodoriDelete_Cancel" : "IrodoriBatch_Select") {
                    model.stopLibraryAudition(); UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil); selecting.toggle(); editing = false; selectedVoices = []
                }.disabled(model.busy).accessibilityIdentifier("IrodoriBatchSelect")
            }
        }
        .onChange(of:model.rows.map(\.id)){ids in selectedVoices.formIntersection(Set(ids))}
        .onDisappear { model.stopLibraryAudition() }
        .sheet(isPresented:$showingBatchDelete) {
            NavigationStack {List {
                Section {Text(NSLocalizedString("IrodoriL10n_Voices_in_use_or_being_previewed_cannot_be_deleted_Speech_settings_a", value: "Voices in use or being previewed cannot be deleted. Speech settings and character assignments will not change. Deletion cannot be undone.", comment: "Irodori and AI interface"))}
                ForEach(batchRows) {row in VStack(alignment:.leading){Text(row.name);Text(model.deletionResults[row.id] ?? (model.canDelete(row) ? NSLocalizedString("IrodoriL10n_Items_to_delete", value: "Items to delete", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_Excluded_because_in_use_or_not_deletable", value: "Excluded because in use or not deletable", comment: "Irodori and AI interface"))).font(.caption).foregroundStyle(.secondary)}}
                if model.batchWorking {Section{ProgressView();Text(model.batchProgress);Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){model.cancelBatch()}}}
                else {Section{Button(String(format: NSLocalizedString("IrodoriL10n_Delete_eligible_items", value: "Delete eligible items (%@)", comment: "Irodori and AI interface"), String(describing: batchRows.filter{model.canDelete($0)}.count)),role:.destructive){confirmBatchDelete=true}.disabled(batchRows.filter{model.canDelete($0)}.isEmpty)}}
            }.navigationTitle(NSLocalizedString("IrodoriL10n_Delete_selected_voices_4f9d97", value: "Delete selected voices", comment: "Irodori and AI interface")).toolbar{ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface")){showingBatchDelete=false}.disabled(model.batchWorking)}}
            .interactiveDismissDisabled(model.batchWorking)
            .modifier(IrodoriVoiceLibraryErrorAlert(model: model))
            .alert(NSLocalizedString("IrodoriL10n_Delete_selected_voices_109402", value: "Delete selected voices?", comment: "Irodori and AI interface"),isPresented:$confirmBatchDelete){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Delete_146915", value: "Delete", comment: "Irodori and AI interface"),role:.destructive){model.deleteSelected(batchRows)}}message:{Text(String(format: NSLocalizedString("IrodoriL10n_Delete_Voices_in_use_are_excluded_and_checked_again_immediately_befo", value: "Delete %@. Voices in use are excluded and checked again immediately before each deletion.", comment: "Irodori and AI interface"), String(describing: batchRows.filter{model.canDelete($0)}.count)))}
            }
        }
        .sheet(isPresented: $showingDuplicates) { IrodoriDuplicateView(model: model) }
        .sheet(item: $details, onDismiss: { if let detailExport { self.detailExport = nil; exporting = detailExport } }) { row in
            IrodoriVoiceDetailsView(model: model, row: row, export: { value in detailExport = value; details = nil })
        }
        .sheet(item: $exporting, onDismiss: {
            if let pendingExport { self.pendingExport = nil; model.export(pendingExport.0, includeOriginal: pendingExport.1) }
        }) { row in IrodoriVoiceExportOptions(model: model, row: row, close: { exporting = nil }, export: { include in pendingExport = (row, include); exporting = nil }) }
        .sheet(item: $batchAction, onDismiss: {
            if let pending = pendingBatchExport { pendingBatchExport = nil; model.exportBatch(pending.0, includeOriginals: pending.1) }
        }) { action in
            IrodoriBatchConfirmation(model: model, rows: batchRows, action: action) { rows, originals in
                pendingBatchExport = (rows, originals); batchAction = nil
            }
        }
        .sheet(item: $model.shareOutput, onDismiss: { model.clearShareOutput() }) { output in IrodoriVoiceActivitySheet(archive: output.archive) }
        .modifier(IrodoriVoiceDeleteConfirmation(model: model, showing: $confirmingDelete, row: $deleting) { success in
            if !success { model.libraryError = model.status }
        })
        .modifier(IrodoriVoiceLibraryErrorAlert(model: model, enabled: !showingBatchDelete && !showingDuplicates && batchAction == nil && details == nil))
    }
}

@available(iOS 16, *)
private struct IrodoriVoiceLibraryErrorAlert: ViewModifier {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    var enabled = true

    func body(content: Content) -> some View {
        content.alert("IrodoriVoice_LibraryOperationFailed", isPresented: Binding(
            get: { enabled && model.libraryError != nil },
            set: { if enabled, !$0 { model.libraryError = nil } }
        ), presenting: model.libraryError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }
}

@available(iOS 16, *)
private struct IrodoriDuplicateView: View {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    @Environment(\.dismiss) private var dismiss
    @State private var keepers: [String: String] = [:]
    @State private var deleting: IrodoriVoiceAssetRow?
    @State private var confirming = false
    @State private var deletionGroup: IrodoriVoiceAssetStore.DuplicateGroup?
    private func known(_ value: String?) -> String { value?.isEmpty == false ? value! : NSLocalizedString("IrodoriBatch_Unknown", comment: "") }
    var body: some View {
        NavigationStack {
            List {
                Section { Text("IrodoriDuplicate_Explanation").fixedSize(horizontal: false, vertical: true) }
                Section {
                    Button("IrodoriDuplicate_Scan") { keepers = [:]; model.scanDuplicates() }.disabled(model.busy || model.playing).accessibilityIdentifier("IrodoriDuplicateScan")
                    if model.busy { ProgressView(); Text(model.batchProgress); Button("IrodoriBatch_CancelWork") { model.cancelBatch() } }
                    if !model.status.isEmpty { Text(model.status).fixedSize(horizontal: false, vertical: true) }
                }
                if let scan = model.duplicateScan {
                    if scan.groups.isEmpty { Text("IrodoriDuplicate_None").accessibilityIdentifier("IrodoriDuplicateNone") }
                    ForEach(scan.groups) { group in
                        Section {
                            Text(String(group.bytes) + " bytes · SHA256 " + group.hash).font(.caption).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            ForEach(group.members) { member in
                                VStack(alignment: .leading, spacing: 8) {
                                    Button { keepers[group.id] = member.id } label: {
                                        HStack { Text(member.name).fixedSize(horizontal: false, vertical: true); Spacer(); if keepers[group.id] == member.id { Image(systemName: "checkmark.circle.fill") } }
                                    }.buttonStyle(.borderless).disabled(model.busy).accessibilityAddTraits(keepers[group.id] == member.id ? .isSelected : []).accessibilityIdentifier("IrodoriDuplicateKeep-" + member.id)
                                    Text(String(format: NSLocalizedString("IrodoriDuplicate_Uses", comment: ""), member.speakerCount))
                                    Text("IrodoriDuplicate_Source") + Text(known(member.sharing.source))
                                    Text("IrodoriDuplicate_Terms") + Text(known(member.sharing.terms))
                                    Text("IrodoriDuplicate_Consent") + Text(known(member.sharing.consent))
                                    Text("IrodoriDuplicate_Rights") + Text(known(member.sharing.rightsStatus == "not-recorded" ? nil : member.sharing.rightsStatus))
                                    Text(member.sharing.hasOriginal ? "IrodoriDuplicate_HasOriginal" : "IrodoriDuplicate_NoOriginal")
                                    if let hash = member.originalMetadataSHA256 { (Text("IrodoriDuplicate_OriginalMetadata") + Text(hash)).font(.caption).lineLimit(2).truncationMode(.middle) }
                                    if let row = (model.rows + model.trashedRows).first(where: { $0.id == member.id }) {
                                        Button("IrodoriDelete_Confirm", role: .destructive) { deleting = row; deletionGroup = group; confirming = true }
                                            .buttonStyle(.borderless)
                                            .disabled(model.busy || keepers[group.id] == nil || keepers[group.id] == member.id || member.speakerCount > 0 || member.inUse || !model.canDelete(row))
                                            .accessibilityIdentifier("IrodoriDuplicateDelete-" + member.id)
                                        if member.speakerCount > 0 || member.inUse { Text("IrodoriDelete_InUse").font(.caption) }
                                    }
                                }.fixedSize(horizontal: false, vertical: true)
                            }
                        } header: { Text("IrodoriDuplicate_ChooseKeeper") }
                    }
                    if !scan.unavailable.isEmpty { Section("IrodoriDuplicate_Unavailable") { ForEach(Array(scan.unavailable.enumerated()), id: \.offset) { _, name in Text(name) } } }
                }
            }
            .navigationTitle("IrodoriDuplicate_Title").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close_button") { model.cancelBatch(); dismiss() }.accessibilityIdentifier("IrodoriDuplicateClose") } }
            .modifier(IrodoriVoiceDeleteConfirmation(model: model, showing: $confirming, row: $deleting, duplicate: { row in
                guard let group = deletionGroup, let keeper = keepers[group.id] else { return }
                model.deleteDuplicate(row, keeping: keeper, group: group)
            }))
            .modifier(IrodoriVoiceLibraryErrorAlert(model: model))
            .onDisappear { model.cancelBatch() }
        }
    }
}

private enum IrodoriBatchAction: String, Identifiable { case speakers, export; var id: String { rawValue } }

@available(iOS 16, *)
private struct IrodoriBatchConfirmation: View {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    let rows: [IrodoriVoiceAssetRow]
    let action: IrodoriBatchAction
    let export: ([IrodoriVoiceAssetRow], Bool) -> Void
    @State private var included: Set<String>
    @State private var names: [String: String]
    @State private var originals = true
    @State private var requestID = UUID()
    @Environment(\.dismiss) private var dismiss
    init(model: IrodoriVoiceRegistrationModel, rows: [IrodoriVoiceAssetRow], action: IrodoriBatchAction, export: @escaping ([IrodoriVoiceAssetRow], Bool) -> Void) {
        self.model = model; self.rows = rows; self.action = action; self.export = export
        _included = State(initialValue: Set(rows.filter { action == .export || ($0.state == .ready && (model.speakerReferences[$0.id] ?? []).isEmpty) }.map(\.id)))
        _names = State(initialValue: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.name) }))
    }
    private var targets: [IrodoriVoiceAssetRow] { rows.filter { included.contains($0.id) } }
    private func completed(_ id: String) -> Bool { model.batchResults.contains { $0.id == id && $0.speakerID != nil } }
    private func known(_ value: String?) -> String {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return NSLocalizedString("IrodoriBatch_Unknown", comment: "") }
        return value
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(String(targets.count) + NSLocalizedString("IrodoriBatch_TargetCount", comment: "")).accessibilityIdentifier("IrodoriBatchTargetCount")
                    Text(action == .speakers ? "IrodoriBatch_AddHelp" : "IrodoriBatch_Warning").fixedSize(horizontal: false, vertical: true)
                    if action == .speakers {Text(NSLocalizedString("IrodoriL10n_Voices_already_used_in_speech_settings_are_initially_excluded_Select", value: "Voices already used in speech settings are initially excluded. Select them to create additional settings with a different speed or other options. Existing names and attributes will not change. New settings become AI candidates.", comment: "Irodori and AI interface")).font(.caption).foregroundStyle(.secondary)}
                    if action == .export { Toggle("IrodoriBatch_Originals", isOn: $originals).accessibilityIdentifier("IrodoriBatchOriginals") }
                }
                ForEach(rows) { row in
                    Section {
                        Toggle(isOn: Binding(get: { included.contains(row.id) }, set: { if $0 { included.insert(row.id) } else { included.remove(row.id) } })) {
                            Text(row.name)
                        }.disabled(model.busy || completed(row.id) || (action == .speakers && row.state != .ready)).accessibilityIdentifier("IrodoriBatchInclude-" + row.id)
                        if action == .speakers {
                            let existing = model.speakerReferences[row.id] ?? []
                            if !existing.isEmpty {
                                Text("IrodoriBatch_Used").font(.caption)
                                ForEach(existing) { Text($0.name).font(.caption) }
                                Text("IrodoriBatch_AnotherHelp").font(.caption)
                            }
                            if row.state != .ready { Text(row.status).font(.caption) }
                            TextField("IrodoriSpeaker_DisplayName", text: Binding(get: { names[row.id] ?? row.name }, set: { names[row.id] = $0 }))
                                .textFieldStyle(.roundedBorder).disabled(model.busy || !included.contains(row.id) || completed(row.id)).accessibilityIdentifier("IrodoriBatchName-" + row.id)
                        } else if let info = model.batchInfo[row.id] {
                            Text(info.hasOriginal && originals ? "IrodoriBatch_WithOriginal" : "IrodoriBatch_WithoutOriginal").font(.caption)
                            Text(NSLocalizedString("IrodoriBatch_Source", comment: "") + known(info.source))
                            Text(NSLocalizedString("IrodoriBatch_Terms", comment: "") + known(info.terms))
                            Text(NSLocalizedString("IrodoriBatch_Consent", comment: "") + known(info.consent))
                            Text(NSLocalizedString("IrodoriBatch_Rights", comment: "") + (info.rightsStatus == "not-recorded" ? known(nil) : known(info.rightsStatus))).font(.caption)
                        } else { ProgressView() }
                        if let result = model.batchResults.first(where: { $0.id == row.id }) {
                            Text(result.error ?? NSLocalizedString("IrodoriBatch_Created", comment: "")).accessibilityIdentifier("IrodoriBatchResult-" + row.id).foregroundStyle(result.speakerID == nil ? Color.red : Color.primary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if model.batchWorking { HStack { ProgressView(); Text(model.batchProgress) } }
                if !model.status.isEmpty, !model.batchResults.isEmpty { Text(model.status).fixedSize(horizontal: false, vertical: true) }

            }.scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom) {
                    VStack {
                        if model.batchWorking { HStack { ProgressView(); Text(model.batchProgress) } }
                Button(action == .speakers ? "IrodoriBatch_AddSpeakers" : "IrodoriBatch_ExportConfirm") {
                    if action == .speakers { model.createBatchSpeakers(targets.map { ($0, names[$0.id] ?? $0.name) }, requestID: requestID) }
                    else { export(targets, originals) }
                }.disabled(model.busy || targets.isEmpty || (action == .export && !targets.allSatisfy { model.batchInfo[$0.id] != nil }))
                    .accessibilityIdentifier("IrodoriBatchConfirm")
                    }.padding(12).frame(maxWidth: .infinity).background(.bar)
                }
                .navigationTitle(action == .speakers ? Text("IrodoriBatch_AddSpeakers") : Text("IrodoriBatch_Export"))
                .navigationBarTitleDisplayMode(.inline)
                .interactiveDismissDisabled(model.busy)
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button(model.busy ? "IrodoriBatch_CancelWork" : "Close_button") { if model.busy { model.cancelBatch() } else { dismiss() } }.accessibilityIdentifier("IrodoriBatchClose")
                } }
                .operationErrorAlert($model.batchInfoError)
                .modifier(IrodoriVoiceLibraryErrorAlert(model: model))
                .task { if action == .export { await model.loadBatchInfo(rows.map(\.id)) } }
        }
    }
}

@available(iOS 16, *)
struct IrodoriVoiceManagementView: View {
    @StateObject private var model: IrodoriVoiceRegistrationModel
    @State private var creation: Creation?
    private struct Creation: Identifiable { let id = UUID(); let mode: IrodoriVoiceCreationMode }
    init() {
        #if DEBUG && targetEnvironment(simulator)
        if IrodoriVoiceRegistrationUITestFixture.enabled { _model = StateObject(wrappedValue: IrodoriVoiceRegistrationUITestFixture.makeModel(speakerID: nil)) }
        else { _model = StateObject(wrappedValue: IrodoriVoiceRegistrationModel()) }
        #else
        _model = StateObject(wrappedValue: IrodoriVoiceRegistrationModel())
        #endif
    }
    var body: some View {
        IrodoriVoiceLibraryView(onCreate: { mode in model.stopLibraryAudition(); creation = Creation(mode: mode) }, model: model, showsCloseButton: false)
            .onAppear { model.activate() }.onDisappear { model.close() }
            .fullScreenCover(item: $creation) { item in
                NavigationStack {
                    IrodoriVoiceRegistrationView(model: model.newDraft(), initialMode: item.mode)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface")) { creation = nil } } }
                }
            }
    }
}

@available(iOS 16, *)
private struct IrodoriVoiceDeleteConfirmation: ViewModifier {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    @Binding var showing: Bool
    @Binding var row: IrodoriVoiceAssetRow?
    var completed: (Bool) -> Void = { _ in }
    var duplicate: ((IrodoriVoiceAssetRow) -> Void)? = nil
    func body(content: Content) -> some View {
        content.alert(NSLocalizedString("IrodoriDelete_Title", comment: ""), isPresented: $showing, presenting: row) { value in
            Button(NSLocalizedString("IrodoriDelete_Confirm", comment: ""), role: .destructive) { if let duplicate { duplicate(value) } else { completed(model.permanentlyDelete(value)) } }
            Button(NSLocalizedString("IrodoriDelete_Cancel", comment: ""), role: .cancel) {}
        } message: { value in Text(String(format: NSLocalizedString("IrodoriDelete_Message", comment: ""), value.name)) }
    }
}

@available(iOS 16, *)
private struct IrodoriVoiceDetailsView: View {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    let row: IrodoriVoiceAssetRow
    let export: (IrodoriVoiceAssetRow) -> Void
    @State private var name: String
    @State private var error: String?
    @State private var confirmingDiscard = false
    @State private var confirmingDelete = false
    @State private var deleting: IrodoriVoiceAssetRow?
    @State private var creatingSpeaker = false
    @State private var openedSpeaker: IrodoriLinkedSpeaker?
    @State private var createdSpeakerID: String?
    @Environment(\.dismiss) private var dismiss
    private var changed: Bool { name != row.name }
    init(model: IrodoriVoiceRegistrationModel, row: IrodoriVoiceAssetRow, export: @escaping (IrodoriVoiceAssetRow) -> Void) {
        self.model = model; self.row = row; self.export = export; _name = State(initialValue: row.name)
    }
    private func clearOwnError() {
        if let error, model.status == error { model.status = "" }
        error = nil
    }
    private func saveChanges() -> Bool {
        guard changed else { clearOwnError(); return true }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        guard model.rename(id: row.id, to: name) else {
            error = model.status
            model.status = ""
            return false
        }
        error = nil; return true
    }
    var body: some View {
        NavigationStack {
            Form {
                Section(NSLocalizedString("IrodoriL10n_Voice_name", value: "Voice name", comment: "Irodori and AI interface")) {
                    TextField(NSLocalizedString("IrodoriL10n_Voice_name", value: "Voice name", comment: "Irodori and AI interface"), text: $name).textFieldStyle(.roundedBorder).autocorrectionDisabled().accessibilityIdentifier("IrodoriDetailName")
                }
                if row.state != .ready { Text(row.status) }
                Section("IrodoriSpeaker_Section") {
                    if let references = model.speakerReferences[row.id], !references.isEmpty {
                        ForEach(references) { speaker in
                            Button { model.stopLibraryAudition(); openedSpeaker = speaker } label: { Label(speaker.name, systemImage: "person.crop.circle") }
                                .accessibilityIdentifier("IrodoriOpenSpeaker-" + speaker.id)
                        }
                        Text("IrodoriSpeaker_MultipleHelp").font(.caption)
                    }
                    Button { model.stopAudio(); creatingSpeaker = true } label: {
                        Label(model.speakerReferences[row.id]?.isEmpty == false ? "IrodoriSpeaker_CreateAnother" : "IrodoriSpeaker_Create", systemImage: "person.badge.plus")
                    }.disabled(!model.canCreateSpeaker(row)).accessibilityIdentifier("IrodoriCreateSpeaker")
                    if createdSpeakerID != nil { Text("IrodoriSpeaker_Created").font(.caption).accessibilityIdentifier("IrodoriSpeakerCreated") }
                }
                Button {
                    if saveChanges() { export(.init(id: row.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), state: row.state)) }
                } label: { Label("IrodoriShare_Title", systemImage: "square.and.arrow.up") }
                    .disabled(model.busy || model.playing || row.state == .missing || row.state == .deleted || row.state == .corrupt || row.state == .conflict)
                    .accessibilityIdentifier("IrodoriShare-" + row.id)
                Button(role: .destructive) {
                    deleting = model.rows.first { $0.id == row.id } ?? row
                    confirmingDelete = true
                } label: { Label("IrodoriDelete_Button", systemImage: "trash") }
                    .disabled(!model.canDelete(row)).foregroundStyle(model.canDelete(row) ? Color.red : Color.secondary)
                    .accessibilityIdentifier("IrodoriDetailDelete")
                    .accessibilityHint(model.canDelete(row) ? "" : NSLocalizedString("IrodoriDelete_InUse", comment: ""))
            }.scrollDismissesKeyboard(.interactively).navigationTitle("IrodoriVoice_Details")
                .operationErrorAlert($error)
                .sheet(isPresented: $creatingSpeaker) {
                    IrodoriSpeakerCreationView(model: model, row: row) { id in createdSpeakerID = id }
                }
                .sheet(item: $openedSpeaker) { speaker in IrodoriSpeakerSettingsHost(speakerID: speaker.id) }
                .interactiveDismissDisabled(changed)
                .modifier(IrodoriVoiceDeleteConfirmation(model: model, showing: $confirmingDelete, row: $deleting) { success in
                    if success { clearOwnError(); dismiss() } else { error = model.status }
                })
                .onDisappear { if let error, model.status == error { model.status = "" } }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("IrodoriDelete_Cancel") { if changed { confirmingDiscard = true } else { clearOwnError(); dismiss() } }.accessibilityIdentifier("IrodoriDetailCancel") }
                    ToolbarItem(placement: .confirmationAction) { Button(NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface")) { if saveChanges() { dismiss() } }.disabled(model.busy).accessibilityIdentifier("IrodoriDetailSave") }
                }
                .alert("IrodoriVoice_DiscardName", isPresented: $confirmingDiscard) {
                    Button("IrodoriVoice_Discard", role: .destructive) { clearOwnError(); dismiss() }
                    Button("IrodoriVoice_KeepEditing", role: .cancel) {}
                }
        }
    }
}

@available(iOS 16, *)
private struct IrodoriSpeakerCreationView: View {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    let row: IrodoriVoiceAssetRow
    let completed: (String) -> Void
    @State private var name: String
    @State private var error: String?
    @State private var requestID = UUID()
    @Environment(\.dismiss) private var dismiss
    init(model: IrodoriVoiceRegistrationModel, row: IrodoriVoiceAssetRow, completed: @escaping (String) -> Void) {
        self.model = model; self.row = row; self.completed = completed
        _name = State(initialValue: model.rows.first { $0.id == row.id }?.name ?? row.name)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section { Text(row.name); Text("IrodoriSpeaker_ConfirmHelp").font(.caption) }
                Section("IrodoriSpeaker_DisplayName") {
                    IrodoriSingleLineInput(text: $name, label: NSLocalizedString("IrodoriSpeaker_DisplayName", comment: ""), identifier: "IrodoriSpeakerName")
                        .frame(height: max(34, UIFont.preferredFont(forTextStyle: .body).lineHeight + 14))
                }
                if !model.canCreateSpeaker(row) { Text("IrodoriSpeaker_Unavailable").fixedSize(horizontal: false, vertical: true) }
            }.scrollDismissesKeyboard(.interactively).navigationTitle("IrodoriSpeaker_CreateTitle")
                .operationErrorAlert($error)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("IrodoriDelete_Cancel") { dismiss() }.accessibilityIdentifier("IrodoriSpeakerCancel") }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("IrodoriSpeaker_Confirm") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            if let id = model.createSpeaker(row, displayName: name, requestID: requestID) { completed(id); dismiss() }
                            else { error = model.status }
                        }.disabled(!model.canCreateSpeaker(row) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("IrodoriSpeakerConfirm")
                    }
                }
        }
    }
}

private struct IrodoriSpeakerSettingsHost: UIViewControllerRepresentable {
    let speakerID: String
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = SpeakerSettingsViewController(); controller.initialSpeakerID = speakerID
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Close_button", comment: ""), primaryAction: UIAction { _ in dismiss() })
        controller.navigationItem.leftBarButtonItem?.accessibilityIdentifier = "IrodoriSpeakerSettingsClose"
        return UINavigationController(rootViewController: controller)
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}

@available(iOS 16, *)
private struct IrodoriVoiceExportOptions: View {
    @ObservedObject var model: IrodoriVoiceRegistrationModel
    let row: IrodoriVoiceAssetRow
    var close: () -> Void
    var export: (Bool) -> Void
    @State private var includeOriginal = false
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(row.name)
                    Text("IrodoriShare_Content").fixedSize(horizontal: false, vertical: true)
                    Toggle("IrodoriShare_IncludeOriginal", isOn: $includeOriginal)
                        .disabled(!model.originalAvailable(row)).accessibilityIdentifier("IrodoriShareOriginal")
                    if !model.originalAvailable(row) { Text("IrodoriShare_OriginalMissing").font(.caption) }
                }
                Section {
                    Label("IrodoriShare_Warning", systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("IrodoriShare_UnknownRights").fixedSize(horizontal: false, vertical: true)
                }
                Button("IrodoriShare_Export") { export(includeOriginal) }
                    .disabled(model.busy || model.playing).accessibilityIdentifier("IrodoriSharePrepare")
            }
            .navigationTitle("IrodoriShare_Title")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("IrodoriDelete_Cancel") { close() } } }
        }
    }
}
private struct IrodoriVoiceActivitySheet: UIViewControllerRepresentable {
    let archive: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [archive], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

#endif
