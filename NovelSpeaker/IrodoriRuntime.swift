import Foundation
#if !os(watchOS) && !targetEnvironment(macCatalyst)
import Metal
#endif

struct IrodoriFailure: LocalizedError { let message: String; var errorDescription: String? { message } }

/// Novel text is data, not an instruction to the v5 text/tag encoder.
enum IrodoriNovelSpeechText {
    private static let v5SignaturePrefix = "v5:"

    static func replacingTagDelimiters(in text: String) -> String {
        let delimiters: Set<Unicode.Scalar> = ["[", "]", "<", ">"]
        guard text.unicodeScalars.contains(where: delimiters.contains) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.map { delimiters.contains($0) ? " " : $0 }))
    }

    static func modelSignature(_ digest: String, isV5: Bool) -> String {
        isV5 ? v5SignaturePrefix + digest : digest
    }

    static func cachePayload(text: String, modelSignature: String) -> String {
        guard modelSignature.hasPrefix(v5SignaturePrefix) else { return "irodori-v2::\(modelSignature)::\(text)" }
        let digest = modelSignature.dropFirst(v5SignaturePrefix.count)
        // Keep existing audio for unaffected text; an old bracketed take may
        // have interpreted a tag, even when its visible text has not changed.
        if replacingTagDelimiters(in: text) == text { return "irodori-v2::\(digest)::\(text)" }
        return "irodori-v5-literal-brackets-v1::\(digest)::\(text)"
    }
}

/// Irodori native input only. Display blocks and their ruby/location mapping stay intact.
enum IrodoriTextChunker {
    static let policyVersion = "sentence80-max100-boundary160-char-v2"
    static let target = 80
    static let maximum = 100
    static let safetyMaximum = 160
    private static let closers: Set<Character> = ["」", "』", "）", ")", "】", "〉", "》", "\"", "'", "\r", "\n", " ", "　", "\t"]

    struct NativeInput: Equatable, Sendable {
        let text: String
        let sourceUTF16Range: NSRange
    }
    // Split the original text first so punctuation and UTF-16 ranges do not move.
    static func nativeInputs(text: String, literalV5Brackets: Bool = false) -> [NativeInput] {
        var offset = 0
        return split(text: text).compactMap { part in
            let range = NSRange(location: offset, length: part.utf16.count)
            offset += range.length
            let spoken = literalV5Brackets ? IrodoriNovelSpeechText.replacingTagDelimiters(in: part) : part
            guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return NativeInput(text: spoken, sourceUTF16Range: range)
        }
    }

    static func split(text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let length = text.count
        if length <= maximum { return [text] }
        // Keep only punctuation offsets and String indices. No character-array copies or
        // repeated count/index walks over the remaining suffix.
        var candidates: [(offset: Int, index: String.Index, sentence: Bool)] = []
        var offset = 0
        for index in text.indices {
            offset += 1
            let scalar = text[index].unicodeScalars.first!.value
            let sentence: Bool
            switch scalar {
            case 0x3002, 0xff01, 0xff1f, 33, 63, 0xff0e, 10: sentence = true
            case 0x3001, 0xff0c, 44, 32, 0x3000, 9: sentence = false
            default: continue
            }
            candidates.append((offset, text.index(after: index), sentence))
        }
        var result: [String] = []
        var start = text.startIndex, startOffset = 0, cursor = 0
        while length - startOffset > maximum {
            while cursor < candidates.count && candidates[cursor].offset <= startOffset { cursor += 1 }
            var sentence: Int?, separator: Int?
            var next = cursor
            while next < candidates.count && candidates[next].offset - startOffset <= maximum {
                let candidate = candidates[next]
                if candidate.sentence {
                    if sentence == nil || abs(candidate.offset - startOffset - target) < abs(candidates[sentence!].offset - startOffset - target) { sentence = next }
                } else if separator == nil || abs(candidate.offset - startOffset - target) < abs(candidates[separator!].offset - startOffset - target) { separator = next }
                next += 1
            }
            let choice = sentence ?? separator ?? (next < candidates.count && candidates[next].offset - startOffset <= safetyMaximum ? next : nil)
            let boundaryIndex: String.Index
            let characterOffset: Int
            if let choice {
                boundaryIndex = candidates[choice].index
                characterOffset = candidates[choice].offset
            } else {
                // Compatibility escape hatch only when no natural boundary is available.
                // Balance the remaining input as before, at whole Character boundaries.
                let remaining = length - startOffset
                let pieces = (remaining + target - 1) / target
                let count = (remaining + pieces - 1) / pieces
                boundaryIndex = text.index(start, offsetBy: count)
                characterOffset = startOffset + count
            }
            var boundary = boundaryIndex
            var boundaryOffset = characterOffset
            while boundary < text.endIndex && boundaryOffset - startOffset < safetyMaximum && closers.contains(text[boundary]) {
                boundary = text.index(after: boundary); boundaryOffset += 1
            }
            result.append(String(text[start..<boundary]))
            start = boundary; startOffset = boundaryOffset; cursor = choice.map { $0 + 1 } ?? cursor
        }
        if start < text.endIndex { result.append(String(text[start...])) }
        return result
    }
}

/// Listening trial: additive padding in source PCM, before TimePitch. Not a minimum-gap detector.
enum IrodoriSentencePause {
    static let policyVersion = "period-terminal-add1000ms-v2"
    static func frames(after text: String, sampleRate: Double) -> Int {
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= 384000,
              text.trimmingCharacters(in:.whitespacesAndNewlines).last == "。" else { return 0 }
        return Int(sampleRate.rounded())
    }
    @discardableResult static func append(_ samples: [Float], text: String, sampleRate: Double, to result: inout [Float]) -> Int {
        result.append(contentsOf:samples)
        let added = frames(after:text,sampleRate:sampleRate)
        result.append(contentsOf:repeatElement(Float(0),count:added))
        return added
    }
}

struct IrodoriConfiguration {
    static let pddDecoder = "w384-48k"
    static let styleID = UInt32.max
    static var isRegistrationUITesting: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("-IrodoriVoiceRegistrationUITesting")
        #else
        return false
        #endif
    }
    #if DEBUG && targetEnvironment(simulator)
    static var registrationUITestConfiguration: Self?
    #endif
    static var supported: Bool {
        if isRegistrationUITesting { return true }
        #if os(watchOS) || targetEnvironment(macCatalyst)
        return false
        #else
        return IrodoriRuntime.devicePlaybackMode != .unsupported
        #endif
    }
    #if !os(watchOS) && !targetEnvironment(macCatalyst)
    fileprivate static let gpuSupported: Bool = {
        let device = MTLCreateSystemDefaultDevice() // Existing capability check, not a diagnostic device allocation.
        IrodoriAllocationTrace.observe(device: device)
        return device?.supportsFamily(.apple7) ?? false
    }()
    #endif
    private static let configurationLock = NSRecursiveLock()
    static let v5StepRange = 8...40
    static let defaultV5Steps = 10
    static func playbackSteps(modelLayout: UInt64?, v5Steps: Int) -> Int64 {
        guard modelLayout == 4 else { return 4 }
        return Int64(min(v5StepRange.upperBound, max(v5StepRange.lowerBound, v5Steps)))
    }
    var model = ""
    var reference = ""
    var instructions = ""
    var fallback = false
    var revision = UUID().uuidString
    var v5Steps = IrodoriConfiguration.defaultV5Steps
    static var current: Self {
        configurationLock.lock(); defer { configurationLock.unlock() }
        #if DEBUG && targetEnvironment(simulator)
        if isRegistrationUITesting, let configuration = registrationUITestConfiguration { return configuration }
        #endif
        let d = UserDefaults.standard.dictionary(forKey: "IrodoriConfiguration") ?? [:]
        return Self(model: d["model"] as? String ?? "", reference: d["reference"] as? String ?? "", instructions: d["instructions"] as? String ?? "", fallback: d["fallback"] as? Bool ?? false, revision: d["revision"] as? String ?? "unconfigured",
                    v5Steps: d["v5Steps"] as? Int ?? Self.defaultV5Steps)
    }
    func save() {
        Self.configurationLock.lock(); defer { Self.configurationLock.unlock() }
        let old = Self.current
        let revision = old.model == model && old.reference == reference && old.instructions == instructions && old.v5Steps == v5Steps ? old.revision : UUID().uuidString
        #if DEBUG && targetEnvironment(simulator)
        if Self.isRegistrationUITesting, Self.registrationUITestConfiguration != nil {
            Self.registrationUITestConfiguration = Self(model: model, reference: reference, instructions: instructions, fallback: fallback, revision: revision, v5Steps: v5Steps)
            return
        }
        #endif
        UserDefaults.standard.set(["model": model, "reference": reference, "instructions": instructions, "fallback": fallback, "revision": revision, "v5Steps": v5Steps], forKey: "IrodoriConfiguration")
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        if old.model != model { Task.detached(priority: .utility) { try? IrodoriVoiceAssetStore.shared.prepareModel(configuration: self) } }
        #endif
    }
    // Compare-and-set shares the same lock as every manual configuration save.
    static func selectFirstDownloadedModelIfUnselected(_ path: String) -> Bool {
        configurationLock.lock(); defer { configurationLock.unlock() }
        guard !path.isEmpty, !Task.isCancelled else { return false }
        var configuration = current
        guard configuration.model.isEmpty else { return false }
        configuration.model = path; configuration.save()
        return true
    }

    static var directory: URL {
        #if DEBUG && targetEnvironment(simulator)
        if isRegistrationUITesting { return FileManager.default.temporaryDirectory.appendingPathComponent("IrodoriRegistrationModels") }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Irodori", isDirectory: true)
    }
    static func isBufferedEngine(_ type: String) -> Bool { type == "VOICEVOX" || type == "IRODORI" }
}

#if DEBUG && !os(watchOS)
enum IrodoriTrace {
    static func message(_ event: String, key: String, voice: String?, detail: String) -> String {
        "[IrodoriTrace] key=\(key.prefix(12)) voice=\(voice ?? "irodori") event=\(event) \(detail)"
    }
    static func nativeInput(key: String, voice: String?, index: Int, total: Int, offset: Int, text: String) -> String {
        message("native_begin", key: key, voice: voice, detail: "chunk=\(index)/\(total) characters=\(text.count) inputUTF16=\(offset):\(text.utf16.count) text=\(String(reflecting: text))")
    }
    static func log(_ event: String, key: String, voice: String?, detail: String) {
        print(message(event, key: key, voice: voice, detail: detail))
    }
}
#endif


/// Advisory only: audio about to be played or written must still use the
/// freshly validated identity. Expiry also picks up out-of-band file changes.
final class IrodoriPlanningSignatureMemo: @unchecked Sendable {
    struct Key: Hashable {
        let voice: String?
        let revision: String
        let model: String
        let reference: String
        let instructions: String
        let steps: Int

        init(voiceIdentifier: String?, configuration: IrodoriConfiguration) {
            voice = voiceIdentifier
            revision = configuration.revision
            model = configuration.model
            reference = configuration.reference
            instructions = configuration.instructions
            steps = configuration.v5Steps
        }
    }
    private let lock = NSLock()
    private var entries: [Key: (signature: String, until: TimeInterval)] = [:]
    private var generation: UInt64 = 0

    func invalidate() {
        lock.lock()
        generation &+= 1
        entries.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func signature(for key: Key, now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                   resolve: () -> String) -> String {
        let time = now()
        lock.lock()
        if let entry = entries[key], time < entry.until {
            lock.unlock()
            return entry.signature
        }
        let resolutionGeneration = generation
        lock.unlock()
        // The resolver can read disk or refresh Realm. Never call under this lock.
        let signature = resolve()
        let until = time + 3
        lock.lock(); defer { lock.unlock() }
        if resolutionGeneration == generation {
            if entries[key] == nil, entries.count >= 64 { entries.removeAll(keepingCapacity: true) }
            entries[key] = (signature, until)
        }
        return signature
    }
}

enum IrodoriVoiceIdentity {
    private static let planningMemo = IrodoriPlanningSignatureMemo()

    static func invalidatePlanningSignatures() { planningMemo.invalidate() }

    static func planningSignature(voiceIdentifier: String?) -> String {
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        let configuration = IrodoriConfiguration.current
        return planningMemo.signature(for: .init(voiceIdentifier: voiceIdentifier, configuration: configuration)) {
            IrodoriVoiceAssetStore.shared.signature(voiceIdentifier: voiceIdentifier, configuration: configuration)
        }
        #else
        return signature(voiceIdentifier: voiceIdentifier)
        #endif
    }

    static func signature(voiceIdentifier: String? = nil) -> String {
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        return IrodoriVoiceAssetStore.shared.signature(voiceIdentifier: voiceIdentifier)
        #else
        return IrodoriConfiguration.current.revision
        #endif
    }
}

#if !os(watchOS) && !targetEnvironment(macCatalyst)
import UIKit
import AVFoundation
import Darwin

/// Low-frequency console point samples, independent of compilation mode. Never creates a Metal device, starts a singleton,
/// reads model contents, waits on main, or retains native models/resources.
enum IrodoriAllocationTrace {
    @TaskLocal static var ownershipID: String?
    struct Snapshot: Equatable, Sendable {
        var footprint: UInt64?, virtual: UInt64?, available: UInt64?
        var metalAllocated: UInt64?, metalRecommended: UInt64?
        var downloads: Int?, badge: Int?
        var resident: UInt64? = nil, vmInternal: UInt64? = nil, vmExternal: UInt64? = nil
        var vmReusable: UInt64? = nil, vmCompressed: UInt64? = nil, vmDevice: UInt64? = nil
    }
    // Host page categories are observations, not an estimate of allocatable memory.
    struct HostVMSnapshot: Equatable, Sendable {
        var queryResult: Int32, pageSizeResult: Int32
        var pageSize: UInt64?, returnedCount: UInt32
        var free: UInt64?, active: UInt64?, inactive: UInt64?, wired: UInt64?
        var speculative: UInt64?, purgeable: UInt64?, compressor: UInt64?
        var internalPages: UInt64?, externalPages: UInt64?
    }
    static func hostVMSnapshot() -> HostVMSnapshot {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        let pageResult = host_page_size(host, &pageSize)
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, host_flavor_t(HOST_VM_INFO64), $0, &count)
            }
        }
        // The categories used below end at internal_page_count (revision 1).
        let requiredBytes = MemoryLayout<vm_statistics64_data_t>.offset(of: \.internal_page_count)! + MemoryLayout<natural_t>.size
        let valid = result == KERN_SUCCESS && Int(count) * MemoryLayout<integer_t>.size >= requiredBytes
        return HostVMSnapshot(queryResult: result, pageSizeResult: pageResult,
            pageSize: pageResult == KERN_SUCCESS ? UInt64(pageSize) : nil, returnedCount: count,
            free: valid ? UInt64(info.free_count) : nil, active: valid ? UInt64(info.active_count) : nil,
            inactive: valid ? UInt64(info.inactive_count) : nil, wired: valid ? UInt64(info.wire_count) : nil,
            speculative: valid ? UInt64(info.speculative_count) : nil, purgeable: valid ? UInt64(info.purgeable_count) : nil,
            compressor: valid ? UInt64(info.compressor_page_count) : nil,
            internalPages: valid ? UInt64(info.internal_page_count) : nil, externalPages: valid ? UInt64(info.external_page_count) : nil)
    }
    static func systemVMFailureLine(status: speech_status, phase: String, request: String?, owner: String?,
                                    sample: () -> HostVMSnapshot = hostVMSnapshot) -> String? {
        guard status == SPEECH_ERROR_OUT_OF_MEMORY else { return nil }
        let vm = sample()
        #if targetEnvironment(simulator)
        let scope = "simulator_host"
        #else
        let scope = "device_system"
        #endif
        func n<T>(_ value: T?) -> String { value.map { String(describing: $0) } ?? "unknown" }
        return "[IrodoriFlow] allocation.system_vm phase=\(token(phase)) t=\(Date().timeIntervalSince1970) ownership=\(token(owner)) request=\(token(request)) status=\(status.rawValue) host_scope=\(scope) host_query_result=\(vm.queryResult) host_page_size_result=\(vm.pageSizeResult) host_page_size_bytes=\(n(vm.pageSize)) host_returned_count=\(vm.returnedCount) host_free_pages=\(n(vm.free)) host_active_pages=\(n(vm.active)) host_inactive_pages=\(n(vm.inactive)) host_wired_pages=\(n(vm.wired)) host_speculative_pages=\(n(vm.speculative)) host_purgeable_pages=\(n(vm.purgeable)) host_compressor_storage_pages=\(n(vm.compressor)) host_internal_pages=\(n(vm.internalPages)) host_external_pages=\(n(vm.externalPages)) host_free_includes_speculative=true host_categories_not_additive=true allocatable_memory_estimate=none available_bytes_scope=process_dirty_limit_remaining"
    }
    static func emitSystemVMOnFailure(_ status: speech_status, phase: String, request: String?, owner: String?) {
        if let line = systemVMFailureLine(status: status, phase: phase, request: request, owner: owner) { print(line) }
    }
    private static let observationLock = NSLock()
    private static weak var observedDevice: MTLDevice?
    private static weak var observedDownloads: NovelDownloadQueue?
    private static var lastDownloadCommand: String?
    static func observe(device: MTLDevice?) { observationLock.lock(); observedDevice = device; observationLock.unlock() }
    static func observe(downloads: NovelDownloadQueue) { observationLock.lock(); observedDownloads = downloads; observationLock.unlock() }
    static func snapshot() -> Snapshot {
        observationLock.lock(); let device = observedDevice, downloads = observedDownloads; observationLock.unlock()
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let recommended: UInt64?
        if #available(iOS 16, *) { recommended = device?.recommendedMaxWorkingSetSize } else { recommended = nil }
        #if targetEnvironment(simulator)
        let available: UInt64? = nil // Simulator does not model the device app's dirty-memory budget.
        #else
        let available: UInt64? = UInt64(os_proc_available_memory())
        #endif
        return Snapshot(footprint: status == KERN_SUCCESS ? info.phys_footprint : nil,
            virtual: status == KERN_SUCCESS ? info.virtual_size : nil, available: available,
            metalAllocated: device.map { UInt64($0.currentAllocatedSize) }, metalRecommended: recommended,
            downloads: downloads?.currentDownloadingNovelCount,
            badge: downloads.map { UserDefaults.standard.integer(forKey: $0.DownloadCountKey) },
            resident: status == KERN_SUCCESS ? info.resident_size : nil,
            vmInternal: status == KERN_SUCCESS ? info.internal : nil,
            vmExternal: status == KERN_SUCCESS ? info.external : nil,
            vmReusable: status == KERN_SUCCESS ? info.reusable : nil,
            vmCompressed: status == KERN_SUCCESS ? info.compressed : nil,
            vmDevice: status == KERN_SUCCESS ? info.device : nil)
    }
    private static func token(_ value: String?) -> String {
        guard let value else { return "none" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard value.count <= 80, value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "invalid" }
        return value
    }
    static func line(phase: String, request: String? = nil, owner: String? = ownershipID,
                     model: String? = nil, modelBytes: UInt64? = nil, detail: String = "", sample: Snapshot) -> String {
        func n<T>(_ value: T?) -> String { value.map { String(describing: $0) } ?? "unknown" }
        let hash = model.flatMap { IrodoriVoiceCompatibility.validHash($0) ? String($0.prefix(12)) : nil } ?? "unknown"
        let pause = sample.badge.map { $0 > 0 ? "true" : "false" } ?? "unknown"
        return "[IrodoriFlow] allocation.memory phase=\(token(phase)) t=\(Date().timeIntervalSince1970) ownership=\(token(owner)) request=\(token(request)) model=\(hash) model_bytes=\(n(modelBytes)) footprint_bytes=\(n(sample.footprint)) virtual_bytes=\(n(sample.virtual)) available_bytes=\(n(sample.available)) available_bytes_scope=process_dirty_limit_remaining metal_allocated_bytes=\(n(sample.metalAllocated)) metal_recommended_bytes=\(n(sample.metalRecommended)) metal_scope=observed_default_device vm_resident_bytes=\(n(sample.resident)) vm_internal_bytes=\(n(sample.vmInternal)) vm_external_bytes=\(n(sample.vmExternal)) vm_reusable_bytes=\(n(sample.vmReusable)) vm_compressed_bytes=\(n(sample.vmCompressed)) vm_device_bytes=\(n(sample.vmDevice)) download_actual_active=\(n(sample.downloads)) download_badge=\(n(sample.badge)) legacy_badge_pause=\(pause) \(detail)"
    }
    static func emit(_ phase: String, request: String? = nil, owner: String? = ownershipID,
                     model: String? = nil, modelBytes: UInt64? = nil, detail: @autoclosure () -> String = "") {
        #if DEBUG
        print(line(phase: phase, request: request, owner: owner, model: model, modelBytes: modelBytes, detail: detail(), sample: snapshot()))
        #endif
    }
    static func downloadCommand(_ command: String) {
        #if DEBUG
        observationLock.lock()
        let changed = lastDownloadCommand != command; lastDownloadCommand = command
        observationLock.unlock()
        if changed { emit("download." + command) }
        #endif
    }
}

struct IrodoriBackgroundAudioExhausted: LocalizedError { var errorDescription: String? { NSLocalizedString("IrodoriSettings_Exhausted", comment: "") } }

private func irodoriChecked(_ status: speech_status) throws {
    if status == SPEECH_CANCELLED { throw CancellationError() }
    if status != SPEECH_OK { throw IrodoriFailure(message: String(cString: speech_last_error())) }
}

private final class IrodoriCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws { if isCancelled { throw CancellationError() } }
}

struct IrodoriCPUPlaybackFailure: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// One rolling process CPU ledger for the serial Irodori backend. Keep GPU
/// boundary samples when locking; the OS does not reset its history there.
private final class IrodoriPlaybackCPUBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(wall: Double, cpu: Double)] = []

    /// Foreground work isn't throttled, but its recent CPU time still counts at lock.
    func observeForeground() {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let needsSample = samples.last.map { now - $0.wall >= 0.4 } ?? true
        lock.unlock()
        if needsSample { used() }
    }

    @discardableResult
    func used() -> Double? {
        guard let processCPU = ProcessCPUClock.totalCPUSeconds() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock(); defer { lock.unlock() }
        if let first = samples.first, processCPU < first.cpu { samples.removeAll() }
        if samples.last.map({ now - $0.wall >= 0.4 }) ?? true { samples.append((now, processCPU)) }
        while samples.count > 2, samples[1].wall <= now - 60 { samples.removeFirst() }
        return processCPU - (samples.first?.cpu ?? processCPU)
    }
}

enum IrodoriPlaybackCPUAdmission {
    static let windowCapacity = 44.0
    static let checkpointHeadroom = 1.0
    static func permits(used: Double, reserving: Double) -> Bool {
        used + reserving <= windowCapacity
    }
}

private final class IrodoriCPUWork {
    let cancellation: IrodoriCancellation
    let budget: IrodoriPlaybackCPUBudget
    let deadline = ProcessInfo.processInfo.systemUptime + 180
    var timedOut = false
    private(set) var phase = "start"
    private(set) var timings: [String: Double] = [:]
    private(set) var waitCount = 0
    private(set) var firstBlockedCPUSeconds: Double?
    private(set) var firstBlockedReserveSeconds: Double?
    private(set) var stopReason: String?
    private let keepWorking: @Sendable () -> Bool
    private let useBudget: Bool
    init(_ cancellation: IrodoriCancellation, _ budget: IrodoriPlaybackCPUBudget, useBudget: Bool, keepWorking: @escaping @Sendable () -> Bool) {
        self.cancellation = cancellation
        self.budget = budget
        self.keepWorking = keepWorking
        self.useBudget = useBudget
    }
    // This object and the native checkpoint run on the same serial worker.
    func measure<T>(_ stage: String, _ operation: () -> T) -> T {
        phase = stage
        let start = ProcessInfo.processInfo.systemUptime
        let initialWait = timings["checkpoint_wait_seconds", default: 0]
        defer {
            let waiting = timings["checkpoint_wait_seconds", default: 0] - initialWait
            timings[stage + "_seconds", default: 0] += max(0, ProcessInfo.processInfo.systemUptime - start - waiting)
        }
        return operation()
    }
    func wait(reserving: Double, before stage: String? = nil) -> Bool {
        if let stage { phase = stage }
        var blockedAt: Double?
        defer {
            if let blockedAt {
                let key = stage == nil ? "checkpoint_wait_seconds" : "admission_wait_seconds"
                timings[key, default: 0] += ProcessInfo.processInfo.systemUptime - blockedAt
                timings[phase + "_budget_wait_seconds", default: 0] += ProcessInfo.processInfo.systemUptime - blockedAt
            }
        }
        while !cancellation.isCancelled {
            guard keepWorking() else { cancellation.cancel(); return false }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline { stopReason = "deadline" }
            else if ProcessInfo.processInfo.thermalState == .critical { stopReason = "thermal_critical" }
            if stopReason == nil && !useBudget {
                budget.observeForeground()
                return true
            }
            guard stopReason == nil, let used = budget.used() else {
                if stopReason == nil { stopReason = "cpu_clock_unavailable" }
                timedOut = true
                return false
            }
            if IrodoriPlaybackCPUAdmission.permits(used: used, reserving: reserving) { return true }
            if blockedAt == nil {
                blockedAt = now
                waitCount += 1
                if firstBlockedCPUSeconds == nil {
                    firstBlockedCPUSeconds = used
                    firstBlockedReserveSeconds = reserving
                }
            }
            Thread.sleep(forTimeInterval: 0.20)
        }
        return false
    }
}

private final class IrodoriPCMSink {
    var pcm: [Float] = []
    func receive(_ data: UnsafePointer<Float>, count: Int) { pcm.append(contentsOf: UnsafeBufferPointer(start: data, count: count)) }
}

/// Only this serial queue owns the model. Cancellation is allowed from lifecycle notifications.
final class IrodoriRuntime: @unchecked Sendable {
    static let shared = IrodoriRuntime()
    private let queue = DispatchQueue(label: "NovelSpeaker.Irodori", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var foreground = true
    private var request: OpaquePointer?
    private var model: OpaquePointer?
    private var loadedModel = ""
    private var cpuModel: OpaquePointer?
    private var loadedCPUModel = ""
    private var cpuCancellation: IrodoriCancellation?
    private let backgroundBudget = IrodoriPlaybackCPUBudget()
    // Collect a physical device identifier; never infer capabilities from simulator host speed.
    private static let cpuPlaybackDevice: String = {
        #if targetEnvironment(simulator)
        return ""
        #else
        guard #available(iOS 18, *) else { return "" }
        var info = utsname()
        guard uname(&info) == 0 else { return "" }
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        #endif
    }()
    enum ProductPlaybackMode { case unsupported, cpuOnly, gpuWithBackgroundCPU }

    static func productPlaybackMode(device: String, iosMajor: Int, gpuFamily7: Bool) -> ProductPlaybackMode {
        // The accelerated CPU path needs iOS 18; simulator uname is never a device ID.
        guard iosMajor >= 18, !device.isEmpty else { return .unsupported }
        if gpuFamily7 { return .gpuWithBackgroundCPU }
        switch device {
        case "iPhone12,1", "iPhone12,3", "iPhone12,5", "iPhone12,8", "iPad12,1", "iPad12,2":
            return .cpuOnly
        default:
            return .unsupported
        }
    }

    static let devicePlaybackMode = productPlaybackMode(device: cpuPlaybackDevice,
        iosMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, gpuFamily7: IrodoriConfiguration.gpuSupported)
    static var supportsCPUPlaybackOnDevice: Bool { devicePlaybackMode == .gpuWithBackgroundCPU }
    static var isCPUOnlyPlaybackDevice: Bool { devicePlaybackMode == .cpuOnly }
    static let mfCPUModelSHA256 = "4f490910588f6ca63165a397c822f7435d438830bbcbb68b36682c96b163d507"
    static let pdd4CPUModelSHA256 = "33b87bec3b9bcc7d777b7ecdaebd2b987584883098e119949f9aaf40cb3ad25d"
    static let pdd2CPUModelSHA256 = "de80a83609274d9808ea59ddcafdf5ec6208b5e7c73aa273493a7b4250f59976"
    static let pddDecoder = IrodoriConfiguration.pddDecoder
    static func pddSteps(modelSHA256: String) -> Int? {
        switch modelSHA256 {
        case pdd4CPUModelSHA256: return 4
        case pdd2CPUModelSHA256: return 2
        default: return nil
        }
    }
    static let captionCPUModelSHA256 = "aa211fe4f6da4f21fedf19099e4b468c06401aedf633d9c382dc88933c45e0f3"
    static func routesPlaybackToCPU(foreground: Bool, supportsBackgroundCPU: Bool, isSE2Probe: Bool) -> Bool {
        isSE2Probe || (!foreground && supportsBackgroundCPU)
    }
    var usesCPUForPlayback: Bool { playbackRoute.usesCPU }
    private var voiceNames: [String: String] = [:]
    #if DEBUG && targetEnvironment(simulator)
    private var lastSuccessfulVoice: [String: String] = [:]
    func successfulVoiceForTesting() async -> [String: String] {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: self.lastSuccessfulVoice) } }
    }
    private var testingCPU = false
    #else
    private let testingCPU = false
    #endif
    private var modelLoads = 0
    private var modelUnloads = 0
    private var sampleRate = 48000.0
    private var observers: [NSObjectProtocol] = []
    private let logLock = NSLock()
    private let measurementSession = UUID().uuidString
    private var monitor: DispatchSourceTimer?
    private var lastCPUSample: (time: Double, seconds: Double)?
    #if DEBUG
    static let prefetchLogProbeEnabledKey = "Irodori.Debug.PrefetchLogProbeEnabled"
    static let prefetchDetailLogDisabledKey = "Irodori.Debug.PrefetchDetailLogDisabled"

    static func prefetchDetailLoggingEnabled(in defaults: UserDefaults = .standard) -> Bool {
        // No preference means no per-scan disk writes. Keep explicit debug choices.
        defaults.object(forKey: prefetchDetailLogDisabledKey) != nil
            && !defaults.bool(forKey: prefetchDetailLogDisabledKey)
    }
    // Accessed only by the two UIKit lifecycle observers on the main queue.
    private var prefetchLogProbeStart: (wall: TimeInterval, cpu: Double, date: Date, logging: Bool, lowPower: Bool)?
    private func beginPrefetchLogProbe() {
        guard UserDefaults.standard.bool(forKey: Self.prefetchLogProbeEnabledKey),
              let cpu = ProcessCPUClock.totalCPUSeconds() else { return }
        prefetchLogProbeStart = (ProcessInfo.processInfo.systemUptime, cpu, Date(),
                                 Self.prefetchDetailLoggingEnabled(),
                                 ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
    private func endPrefetchLogProbe() {
        guard let start = prefetchLogProbeStart else { return }
        prefetchLogProbeStart = nil
        let elapsed = ProcessInfo.processInfo.systemUptime - start.wall
        guard elapsed > 0, let cpu = ProcessCPUClock.totalCPUSeconds(), cpu >= start.cpu else { return }
        let used = cpu - start.cpu
        record([
            "event": "prefetch_log_ab_sample",
            "start_date": ISO8601DateFormatter().string(from: start.date),
            "elapsed_seconds": elapsed, "process_cpu_seconds": used,
            "mean_process_cpu_percent": used / elapsed * 100,
            "prefetch_detail_log_enabled": start.logging, "low_power_mode": start.lowPower
        ])
    }
    #endif
    private init() {
        // Initial state is synchronized with UIKit before any queue work can start.
        if Thread.isMainThread { foreground = UIApplication.shared.applicationState == .active }
        else { DispatchQueue.main.sync { self.foreground = UIApplication.shared.applicationState == .active } }
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.setForeground(false) })
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.setForeground(true) })
        #if DEBUG
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.beginPrefetchLogProbe() })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in self?.endPrefetchLogProbe() })
        #endif
        observers.append(NotificationCenter.default.addObserver(forName: StorefrontFeaturePolicy.changed, object: nil, queue: .main) { [weak self] _ in
            if StorefrontFeaturePolicy.isRestricted { self?.cancel() }
        })
    }
    private var playbackLifecycleRevision: UInt64 = 0
    var playbackRoute: (usesCPU: Bool, revision: UInt64, foreground: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (Self.routesPlaybackToCPU(foreground: foreground, supportsBackgroundCPU: Self.supportsCPUPlaybackOnDevice,
                                         isSE2Probe: Self.isCPUOnlyPlaybackDevice), playbackLifecycleRevision, foreground)
    }
    private func setForeground(_ value: Bool) {
        backgroundBudget.used()
        lock.lock()
        let changed = foreground != value
        if changed { playbackLifecycleRevision &+= 1 }
        foreground = value
        if !value, let request { speech_request_cancel(request) }
        // Demand is retried for the new lifecycle. Cancel the old CPU attempt
        // even on SE 2, where the engine/key stays the same but its budget changes.
        if changed { cpuCancellation?.cancel() }
        lock.unlock()
        #if DEBUG
        print("[IrodoriFlow] lifecycle t=\(Date().timeIntervalSince1970) foreground=\(value) native_active=\(hasActiveRequest)")
        #endif
        if changed, StorySpeaker.shared.speaker.speechBlockArray.contains(where: { $0.type == "IRODORI" }) {
            if !value {
                VoicevoxCore.shared.scheduleCancelPendingPrefetch()
                VoicevoxCacheGenerator.shared.stopIfFollowingPlayback(reason: NSLocalizedString("IrodoriL10n_Irodori_background_transition", value: "Irodori background transition", comment: "Irodori and AI interface"))
            } else {
                VoicevoxCacheGenerator.shared.stopLockedIrodoriFill()
            }
        }
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        if let request { speech_request_cancel(request) }
        cpuCancellation?.cancel()
    }
    var canGenerate: Bool { lock.lock(); defer { lock.unlock() }; return foreground }
    var hasActiveRequest: Bool { lock.lock(); defer { lock.unlock() }; return request != nil || cpuCancellation != nil }

    /// Called only while VoicevoxCore holds the shared native-model lease.
    /// Called only after successful synthesis, with the exact resolved model and request values.
    private static func generationRecipe(parameters: IrodoriVoiceGenerationParameters, input: IrodoriVoiceAssetStore.Input, model: OpaquePointer?, modelBytes: UInt64?, nativeTexts: [String]) -> IrodoriVoiceGenerationRecipe? {
        var info: OpaquePointer?
        guard let modelBytes, speech_model_get_info(model, &info) == SPEECH_OK, let info else { return nil }
        defer { speech_model_info_free(info) }
        var floats: [String: Double] = [:]
        for (name, key) in [("speed", SPEECH_OPT_SPEED), ("guidanceText", SPEECH_OPT_CFG_SCALE_TEXT), ("guidanceSpeaker", SPEECH_OPT_CFG_SCALE_SPEAKER), ("guidanceInstructions", SPEECH_OPT_CFG_SCALE_INSTRUCTIONS), ("guidanceVoiceCaption", SPEECH_OPT_CFG_SCALE_VOICE_CAPTION)] {
            var value = 0.0
            if speech_model_info_takes(info, key) != 0, speech_model_info_option_default_float(info, key, &value) == SPEECH_OK, value.isFinite { floats[name] = value }
        }
        if let speed = parameters.speed { floats["speed"] = speed }
        if let weight = parameters.captionWeight { floats[input.isV5 ? "guidanceVoiceCaption" : "guidanceInstructions"] = weight }
        let recipe = IrodoriVoiceGenerationRecipe(version: 1, caption: parameters.caption, text: parameters.text, nativeTexts: nativeTexts,
            seed: parameters.seed, steps: parameters.steps, effectiveFloatOptions: floats, modelSHA256: input.modelSHA256, modelBytes: modelBytes,
            runtimeVersion: IrodoriVoiceAssetStore.runtimeVersion, speechCommit: IrodoriModelCatalog.bundledCommit, chunkPolicy: IrodoriTextChunker.policyVersion)
        return recipe.isValid ? recipe : nil
    }

    struct GeneratedAudio: Sendable {
        let audio: Data
        let recipe: IrodoriVoiceGenerationRecipe?
    }
    func synthesizeWithOwnedModel(text: String, voiceIdentifier: String? = nil, generation: IrodoriVoiceGenerationParameters? = nil, referenceOverride: URL? = nil) async throws -> Data {
        try await synthesizeResultWithOwnedModel(text: text, voiceIdentifier: voiceIdentifier, generation: generation, referenceOverride: referenceOverride).audio
    }
    /// Audition in the foreground using the same engine as foreground playback.
    /// Both registered rows and unsaved voice candidates must bypass Metal on SE 2.
    func auditionWithOwnedModel(text: String, voiceIdentifier: String?, referenceOverride: URL?) async throws -> Data {
        if Self.routesPlaybackToCPU(foreground: true, supportsBackgroundCPU: Self.supportsCPUPlaybackOnDevice,
                                   isSE2Probe: Self.isCPUOnlyPlaybackDevice) {
            return try await synthesizeCPUWithOwnedModel(text: text, voiceIdentifier: voiceIdentifier,
                                                        referenceOverride: referenceOverride, requiresForeground: true)
        }
        return try await synthesizeWithOwnedModel(text: text, voiceIdentifier: voiceIdentifier,
                                                  referenceOverride: referenceOverride)
    }

    func generateVoiceSourceWithOwnedModel(_ generation: IrodoriVoiceGenerationParameters) async throws -> GeneratedAudio {
        try await synthesizeResultWithOwnedModel(text: generation.text, generation: generation)
    }
    func synthesizeCPUWithOwnedModel(text: String, voiceIdentifier: String?, referenceOverride: URL? = nil,
                                    requiresForeground: Bool = false, keepWorking: @escaping @Sendable () -> Bool = { true }) async throws -> Data {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        try Task.checkCancellation()
        let route = playbackRoute
        guard route.usesCPU, !requiresForeground || route.foreground else { throw CancellationError() }
        let requestAt = ProcessInfo.processInfo.systemUptime
        let isSE2 = Self.isCPUOnlyPlaybackDevice
        var configuration = IrodoriConfiguration.current
        if referenceOverride != nil { configuration.reference = "" }
        let lease = try IrodoriVoiceAssetStore.shared.beginUse(voiceIdentifier)
        defer { withExtendedLifetime(lease) {} }
        let input: IrodoriVoiceAssetStore.Input
        do {
            input = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier: voiceIdentifier, configuration: configuration,
                                                                   includeBundledDefault: referenceOverride == nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IrodoriCPUPlaybackFailure(reason: error.localizedDescription)
        }
        // CPU accepts the built-in models or a verified, installed signed addition.
        // Metadata alone must not enable a new model in the background.
        let supportedHashes = isSE2 ? [Self.mfCPUModelSHA256]
            : [Self.captionCPUModelSHA256, Self.mfCPUModelSHA256]
        let builtInPDD = Self.pddSteps(modelSHA256: input.modelSHA256)
        let signed: IrodoriModelCatalog.Entry?
        if builtInPDD == nil && !supportedHashes.contains(input.modelSHA256) {
            signed = await IrodoriModelInstaller.shared.signedPlaybackEntry(forHash: input.modelSHA256, selectedPath: configuration.model)
        } else { signed = nil }
        let pddSteps = builtInPDD ?? signed?.pddSteps
        guard pddSteps != nil || supportedHashes.contains(input.modelSHA256) || signed != nil else {
            let message = isSE2
                ? NSLocalizedString("IrodoriSE2PlaybackRequiresMF", value: "Select PDD4, PDD2, or an installed v5 Small-MF model to preview voices or read aloud on this device.", comment: "Irodori CPU playback")
                : NSLocalizedString("IrodoriCPUUnsupportedModel", value: "This Irodori-TTS model cannot be used for background synthesis on this device.", comment: "Irodori CPU playback")
            throw IrodoriCPUPlaybackFailure(reason: message)
        }
        let referenceURL = referenceOverride ?? input.voice
        let referenceHash: String
        if let referenceOverride {
            let binding = try IrodoriVoiceCompatibility(metadata: IrodoriGGUF.read(referenceOverride, voice: true))
            guard binding.accepts(model: try IrodoriGGUF.read(input.model), runtime: IrodoriVoiceAssetStore.runtimeVersion) else {
                throw IrodoriAssetFailure(code: "incompatible")
            }
            referenceHash = try IrodoriVoiceAssetStore.streamHash(referenceOverride, maximum: IrodoriVoiceAssetStore.maximumVoiceBytes)
        } else { referenceHash = input.voiceSHA256 }
        let chunks = IrodoriTextChunker.nativeInputs(text: text, literalV5Brackets: true)
        if chunks.isEmpty { return try Self.wav(Array(repeating: Float(0), count: 4800), rate: 48000) }
        let token = IrodoriCancellation()
        let enqueuedAt = ProcessInfo.processInfo.systemUptime
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    let startedAt = ProcessInfo.processInfo.systemUptime
                    let startedCPU = ProcessCPUClock.totalCPUSeconds()
                    let startedThreadCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    self.lock.lock()
                    self.cpuCancellation = token
                    if self.playbackLifecycleRevision != route.revision { token.cancel() }
                    self.lock.unlock()
                    defer {
                        self.lock.lock()
                        self.cpuCancellation = nil
                        self.lock.unlock()
                    }
                    let work = IrodoriCPUWork(token, self.backgroundBudget, useBudget: !route.foreground, keepWorking: keepWorking)
                    let modelKind = pddSteps.map { "v5_small_pdd\($0)_q8_0" } ?? (input.modelSHA256 == Self.mfCPUModelSHA256 ? "v5_small_mf_q8_0" : "v5_small_q4_k")
                    var metrics: [String: Any] = [
                        "event": route.foreground ? "cpu_foreground_attempt" : "cpu_background_attempt",
                        "model_kind": modelKind, "steps": input.playbackSteps,
                        "chunks": chunks.count, "predicted_frames": 0,
                        "reference_kind": referenceOverride == nil ? "playback_voice" : "draft",
                        "input_seconds": enqueuedAt - requestAt, "queue_seconds": startedAt - enqueuedAt,
                        "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
                        "model_reloaded": false
                    ]
                    defer {
                        metrics["wall_seconds"] = ProcessInfo.processInfo.systemUptime - startedAt
                        metrics["budget_wait_count"] = work.waitCount
                        metrics["admission_wait_seconds"] = 0.0
                        metrics["checkpoint_wait_seconds"] = 0.0
                        for (key, value) in work.timings { metrics[key] = value }
                        if let used = work.firstBlockedCPUSeconds { metrics["first_blocked_cpu_60s"] = used }
                        if let reserve = work.firstBlockedReserveSeconds { metrics["first_blocked_reserve_seconds"] = reserve }
                        if let reason = work.stopReason { metrics["budget_stop_reason"] = reason }
                        if let startedCPU, let finishedCPU = ProcessCPUClock.totalCPUSeconds() {
                            metrics["process_cpu_seconds"] = max(0, finishedCPU - startedCPU)
                        }
                        let finishedThreadCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                        if startedThreadCPU > 0, finishedThreadCPU >= startedThreadCPU {
                            metrics["synthesis_thread_cpu_seconds"] = Double(finishedThreadCPU - startedThreadCPU) / 1_000_000_000
                        }
                        self.record(metrics)
                    }
                    let context = Unmanaged.passUnretained(work).toOpaque()
                    let checkpoint: NSIrodoriCPUCheckpoint = { raw in
                        guard let raw else { return 1 }
                        return Unmanaged<IrodoriCPUWork>.fromOpaque(raw).takeUnretainedValue().wait(reserving: IrodoriPlaybackCPUAdmission.checkpointHeadroom) ? 0 : 1
                    }
                    func check(_ status: NSIrodoriCPUStatus, _ stage: String) throws {
                        try token.check()
                        if status == NSIrodoriCPUOK { return }
                        if work.timedOut {
                            throw IrodoriCPUPlaybackFailure(reason: NSLocalizedString("IrodoriCPUUnavailableBudget", value: "Background synthesis could not continue within the CPU budget.", comment: "Irodori CPU playback"))
                        }
                        let format = route.foreground
                            ? NSLocalizedString("IrodoriCPUForegroundFailure", value: "Irodori-TTS CPU synthesis failed (%@, code %d).", comment: "Irodori CPU playback")
                            : NSLocalizedString("IrodoriCPUFailure", value: "Irodori-TTS background synthesis failed (%@, code %d).", comment: "Irodori CPU playback")
                        let reason = String(format: format, stage, Int(status.rawValue))
                        throw IrodoriCPUPlaybackFailure(reason: reason)
                    }
                    do {
                        try token.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        if self.loadedCPUModel != input.modelSHA256 {
                            metrics["model_reloaded"] = true
                            work.measure("unload") { self.freeModel() }
                            guard work.wait(reserving: 5, before: "load") else { try check(NSIrodoriCPUFailed, "load"); throw CancellationError() }
                            var model: OpaquePointer?
                            var diagnostic: UnsafePointer<CChar>?
                            let status = work.measure("load") {
                                input.model.path.withCString { path in
                                    return nsirodori_cpu_open_with_diagnostic(path, &model, &diagnostic)
                                }
                            }
                            if let diagnostic { metrics["load_failure_category"] = String(cString: diagnostic) }
                            do { try check(status, "load") } catch {
                                nsirodori_cpu_close(model)
                                throw error
                            }
                            self.cpuModel = model
                            self.loadedCPUModel = input.modelSHA256
                        }
                        var pcm = [Float]()
                        for chunk in chunks {
                            try token.check()
                            guard work.wait(reserving: 2, before: "prepare") else { try check(NSIrodoriCPUFailed, "prepare"); throw CancellationError() }
                            var plan: OpaquePointer?
                            var frames: Int32 = 0
                            defer { nsirodori_cpu_discard(plan) }
                            let voice = referenceURL?.path ?? ""
                            let status = work.measure("prepare") {
                                voice.withCString { ref in
                                    chunk.text.withCString { message in
                                        input.instructions.withCString { style in
                                            referenceHash.withCString { voiceHash in
                                                nsirodori_cpu_prepare(self.cpuModel, ref, voiceHash, message, style, 1, pddSteps == nil ? Int32(input.playbackSteps) : 0, checkpoint, context, &plan, &frames)
                                            }
                                        }
                                    }
                                }
                            }
                            try check(status, "prepare")
                            metrics["predicted_frames"] = (metrics["predicted_frames"] as? Int ?? 0) + Int(frames)
                            // Reserve only the headroom for the next native checkpoint, not the
                            // full utterance. The same rolling ledger throttles checkpoints.
                            guard work.wait(reserving: IrodoriPlaybackCPUAdmission.checkpointHeadroom, before: "render") else { try check(NSIrodoriCPUFailed, "render"); throw CancellationError() }
                            var samples: UnsafeMutablePointer<Float>?
                            var count = 0
                            defer { nsirodori_cpu_free_pcm(samples) }
                            try check(work.measure("render") {
                                ActivityIndicatorManager.withSynthesis {
                                    nsirodori_cpu_render(self.cpuModel, plan, checkpoint, context, &samples, &count)
                                }
                            }, "render")
                            guard let samples, count > 0 else { try check(NSIrodoriCPUFailed, "audio"); throw CancellationError() }
                            IrodoriSentencePause.append(Array(UnsafeBufferPointer(start: samples, count: count)), text: chunk.text, sampleRate: 48000, to: &pcm)
                        }
                        try token.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        let current = IrodoriConfiguration.current
                        guard self.playbackRoute.revision == route.revision, current.revision == configuration.revision else { throw CancellationError() }
                        if let referenceOverride {
                            // A draft does not use the configured or bundled default voice.
                            // Revalidate the exact model and draft used for this audition.
                            let currentInput = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier: voiceIdentifier,
                                configuration: configuration, cachedOnly: true, includeBundledDefault: false)
                            guard currentInput.signature == input.signature,
                                  try IrodoriVoiceAssetStore.streamHash(referenceOverride,
                                    maximum: IrodoriVoiceAssetStore.maximumVoiceBytes) == referenceHash else { throw CancellationError() }
                        } else {
                            guard IrodoriVoiceIdentity.signature(voiceIdentifier: voiceIdentifier) == input.signature else { throw CancellationError() }
                        }
                        let wav = try Self.wav(pcm, rate: 48000)
                        metrics["event"] = route.foreground ? "cpu_foreground_synthesis" : "cpu_background_synthesis"
                        metrics["outcome"] = "ok"
                        metrics["audio_seconds"] = Double(pcm.count) / 48000
                        continuation.resume(returning: wav)
                    } catch {
                        metrics["outcome"] = error is CancellationError ? "cancelled" : "failed"
                        metrics["last_phase"] = work.phase
                        let currentRoute = self.playbackRoute
                        let preserveForLock = error is CancellationError && isSE2 && !requiresForeground &&
                            referenceOverride == nil && route.foreground && !currentRoute.foreground &&
                            currentRoute.revision == route.revision &+ 1 && self.cpuModel != nil &&
                            self.loadedCPUModel == input.modelSHA256 &&
                            IrodoriConfiguration.current.revision == configuration.revision
                        if preserveForLock {
                            metrics["model_retained_for_lock"] = true
                            continuation.resume(throwing: BufferedModelPreservingCancellation())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        }, onCancel: { token.cancel() })
    }

    private func synthesizeResultWithOwnedModel(text: String, voiceIdentifier: String? = nil, generation: IrodoriVoiceGenerationParameters? = nil, referenceOverride: URL? = nil) async throws -> GeneratedAudio {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        try Task.checkCancellation()
        let voiceLease = try IrodoriVoiceAssetStore.shared.beginUse(voiceIdentifier)
        defer { withExtendedLifetime(voiceLease) {} }
        let originalInputs = IrodoriTextChunker.nativeInputs(text: text)
        guard !originalInputs.isEmpty else { throw IrodoriFailure(message: "the text is empty after normalization; give a text to speak") }

        var config = IrodoriConfiguration.current
        if let generation { try generation.validate(); config.reference = ""; config.instructions = generation.caption }
        if referenceOverride != nil { config.reference = "" }
        var input: IrodoriVoiceAssetStore.Input
        do { input = try IrodoriVoiceAssetStore.shared.resolve(voiceIdentifier: voiceIdentifier, configuration: config, includeBundledDefault: generation == nil && referenceOverride == nil) }
        catch is CancellationError { throw CancellationError() }
        catch { throw IrodoriFailure(message: error.localizedDescription) }
        if let referenceOverride {
            let hash = try IrodoriVoiceAssetStore.streamHash(referenceOverride, maximum: IrodoriVoiceAssetStore.maximumVoiceBytes)
            input = .init(model: input.model, modelSHA256: input.modelSHA256, voice: referenceOverride, voiceSHA256: hash, instructions: input.instructions, signature: input.signature, isV5: input.isV5, playbackSteps: input.playbackSteps, pdd: input.pdd)
        }
        let resolvedInput = input
        let literalV5Brackets = input.isV5 && generation == nil && referenceOverride == nil
        let nativeInputs = literalV5Brackets ? IrodoriTextChunker.nativeInputs(text: text, literalV5Brackets: true) : originalInputs
        if nativeInputs.isEmpty {
            // A block made only of replaced brackets needs no native synthesis.
            try Task.checkCancellation()
            return GeneratedAudio(audio: try Self.wav([Float](repeating: 0, count: 4800), rate: 48000), recipe: nil)
        }
        let recipeModelBytes = (try? input.model.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
        let capturedConfig = config
        let cancellation = IrodoriCancellation()
        let allocationRequestID = UUID().uuidString
        let allocationOwner = IrodoriAllocationTrace.ownershipID
        #if DEBUG
        let flowID = allocationRequestID
        let flowStarted = ProcessInfo.processInfo.systemUptime
        #endif
        return try await withTaskCancellationHandler(operation: {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var allocationStage = "preflight"
                var allocationBytes: UInt64?
                do {
                    #if DEBUG
                    print("[IrodoriFlow] runtime.begin id=\(flowID) t=\(Date().timeIntervalSince1970) foreground=\(self.canGenerate) chars=\(text.count) model_cached=\(self.loadedModel == resolvedInput.modelSHA256) ownership=\(allocationOwner ?? "none") model=\(resolvedInput.modelSHA256.prefix(12))")
                    #endif
                    try cancellation.check()
                    try StorefrontFeaturePolicy.requireOptionalFeatures()
                    guard (IrodoriConfiguration.supported && !Self.isCPUOnlyPlaybackDevice) || self.testingCPU else {
                        let message = Self.isCPUOnlyPlaybackDevice
                            ? NSLocalizedString("IrodoriSE2GPUUnavailable", value: "This operation is not available in the CPU mode on this device.", comment: "Irodori CPU playback")
                            : NSLocalizedString("IrodoriL10n_Irodori_TTS_requires_Apple_GPU_Family_7_or_later_A14_or_M1_and_later", value: "Irodori-TTS requires iOS 18 or later and an A13 device or an Apple GPU Family 7 or later device.", comment: "Irodori and AI interface")
                        throw IrodoriFailure(message: message)
                    }
                    guard self.canGenerate else { throw IrodoriBackgroundAudioExhausted() }
                    guard !capturedConfig.model.isEmpty else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Import_an_Irodori_TTS_model_in_settings", value: "Import an Irodori-TTS model in settings.", comment: "Irodori and AI interface")) }
                    let start = ProcessInfo.processInfo.systemUptime
                    self.backgroundBudget.used()
                    defer { self.backgroundBudget.used() }
                    var loadSeconds = 0.0
                    self.beginMonitoring()
                    defer { self.monitor?.cancel(); self.monitor = nil }
                    let modelIdentity = resolvedInput.modelSHA256
                    if self.loadedModel != modelIdentity {
                        allocationStage = "model_load"
                        allocationBytes = (try? resolvedInput.model.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64($0) }
                        IrodoriAllocationTrace.emit("runtime.before_model_release", request: allocationRequestID, owner: allocationOwner, model: modelIdentity, modelBytes: allocationBytes, detail: "previous_model=\(self.loadedModel.isEmpty ? "none" : String(self.loadedModel.prefix(12))) loaded=\(self.model != nil)")
                        self.freeModel()
                        IrodoriAllocationTrace.emit("runtime.after_model_release", request: allocationRequestID, owner: allocationOwner, model: modelIdentity, modelBytes: allocationBytes, detail: "loaded=\(self.model != nil)")
                        var params: OpaquePointer?
                        try irodoriChecked(speech_load_params_new(&params)); defer { speech_load_params_free(params) }
                        try irodoriChecked(speech_load_params_set_device(params, self.testingCPU ? "cpu" : "gpu"))
                        try irodoriChecked(speech_load_params_set_warmup(params, 0))
                        IrodoriAllocationTrace.emit("runtime.model_load_begin", request: allocationRequestID, owner: allocationOwner, model: modelIdentity, modelBytes: allocationBytes)
                        let loadStatus = speech_model_load(resolvedInput.model.path, params, &self.model)
                        IrodoriAllocationTrace.emit("runtime.model_load_end", request: allocationRequestID, owner: allocationOwner, model: modelIdentity, modelBytes: allocationBytes, detail: "status=\(loadStatus.rawValue) loaded=\(self.model != nil)")
                        IrodoriAllocationTrace.emitSystemVMOnFailure(loadStatus, phase: "model_load", request: allocationRequestID, owner: allocationOwner)
                        try irodoriChecked(loadStatus)

                        var info: OpaquePointer?
                        try irodoriChecked(speech_model_get_info(self.model, &info)); defer { speech_model_info_free(info) }
                        self.sampleRate = Double(speech_model_info_sample_rate(info))
                        self.loadedModel = modelIdentity
                        self.modelLoads += 1
                        self.record(["event": "model_loaded", "loads": self.modelLoads, "unloads": self.modelUnloads])
                        loadSeconds = ProcessInfo.processInfo.systemUptime - start
                    }
                    allocationStage = "synthesis"
                    try cancellation.check()
                    var voiceName = "none"
                    if let reference = resolvedInput.voice {
                        let referenceIdentity = resolvedInput.voiceSHA256
                        if let cached = self.voiceNames[referenceIdentity] { voiceName = cached }
                        else {
                            voiceName = "reference-" + String(self.voiceNames.count)
                            try irodoriChecked(speech_voice_add(self.model, voiceName, reference.path))
                            self.voiceNames[referenceIdentity] = voiceName
                        }
                    }
                    var pcm: [Float] = []
                    let chunks = nativeInputs
                    #if DEBUG
                    let traceKey = VoicevoxDiskCacheStore.key(text: text, styleId: IrodoriConfiguration.styleID, voiceIdentifier: voiceIdentifier)
                    var traceIndex = 0
                    #endif
                    for input in chunks {
                        let chunk = input.text
                        try cancellation.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        guard self.canGenerate else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Irodori_TTS_synthesis_stopped_because_the_app_entered_the_background", value: "Irodori-TTS: synthesis stopped because the app entered the background.", comment: "Irodori and AI interface")) }
                        var req: OpaquePointer?
                        try irodoriChecked(speech_request_new(self.model, &req))
                        defer { speech_request_free(req) }
                        try irodoriChecked(speech_request_set_text(req, chunk))
                        try irodoriChecked(speech_request_set_string(req, SPEECH_OPT_VOICE, voiceName))
                        let captionKey = generation != nil && resolvedInput.isV5 ? SPEECH_OPT_VOICE_CAPTION : SPEECH_OPT_INSTRUCTIONS
                        try irodoriChecked(speech_request_set_string(req, captionKey, resolvedInput.instructions))
                        if resolvedInput.pdd {
                            try irodoriChecked(speech_request_set_string(req, SPEECH_OPT_CODEC_DECODER, Self.pddDecoder))
                        } else {
                            try irodoriChecked(speech_request_set_int(req, SPEECH_OPT_STEPS, generation?.steps ?? resolvedInput.playbackSteps))
                        }
                        try irodoriChecked(speech_request_set_int(req, SPEECH_OPT_SEED, generation?.seed ?? 1))
                        if let speed = generation?.speed { try irodoriChecked(speech_request_set_float(req, SPEECH_OPT_SPEED, speed)) }
                        if let weight = generation?.captionWeight { try irodoriChecked(speech_request_set_float(req, resolvedInput.isV5 ? SPEECH_OPT_CFG_SCALE_VOICE_CAPTION : SPEECH_OPT_CFG_SCALE_INSTRUCTIONS, weight)) }
                        self.lock.lock(); self.request = req
                        if !self.foreground || cancellation.isCancelled || !StorefrontFeaturePolicy.allowsOptionalFeatures { speech_request_cancel(req) }
                        self.lock.unlock()
                        let sink = IrodoriPCMSink()
                        #if DEBUG
                        traceIndex += 1
                        let traceStarted = ProcessInfo.processInfo.systemUptime
                        print("[IrodoriFlow] native.begin id=\(flowID) key=\(traceKey.prefix(12)) chunk=\(traceIndex)/\(chunks.count) foreground=\(self.canGenerate)")
                        #endif
                        let status = ActivityIndicatorManager.withSynthesis { speech_synthesize(req, { p, n, ctx in
                            guard let p, let ctx else { return 1 }
                            Unmanaged<IrodoriPCMSink>.fromOpaque(ctx).takeUnretainedValue().receive(p, count: n); return 0
                        }, Unmanaged.passUnretained(sink).toOpaque()) }
                        self.lock.lock(); self.request = nil; self.lock.unlock()
                        #if DEBUG
                        print("[IrodoriFlow] native.end id=\(flowID) chunk=\(traceIndex) status=\(status.rawValue) seconds=\(ProcessInfo.processInfo.systemUptime - traceStarted)")
                        IrodoriTrace.log("native_result", key: traceKey, voice: voiceIdentifier, detail: "chunk=\(traceIndex)/\(chunks.count) status=\(status) seconds=\(ProcessInfo.processInfo.systemUptime - traceStarted) audio_seconds=\(Double(sink.pcm.count) / self.sampleRate)")
                        #endif
                        IrodoriAllocationTrace.emitSystemVMOnFailure(status, phase: "synthesis", request: allocationRequestID, owner: allocationOwner)
                        try irodoriChecked(status)
                        
                        if generation == nil {
                            // Apply once per fresh native result, including the final
                            // chunk of a displayed block. Cache reads never pass here.
                            IrodoriSentencePause.append(sink.pcm,text:chunk,sampleRate:self.sampleRate,to:&pcm)
                        } else {
                            // Voice-source creation must not gain training/reference padding.
                            pcm.append(contentsOf:sink.pcm)
                        }
                    }
                    try cancellation.check()
                    try StorefrontFeaturePolicy.requireOptionalFeatures()
                    guard capturedConfig.revision == IrodoriConfiguration.current.revision else { throw CancellationError() }
                    if generation == nil && referenceOverride == nil, resolvedInput.signature != IrodoriVoiceIdentity.signature(voiceIdentifier: voiceIdentifier) { throw CancellationError() }
                    let wav = try generation == nil ? Self.wav(pcm, rate: self.sampleRate) : Self.referenceWav(pcm, rate: self.sampleRate)
                    #if DEBUG && targetEnvironment(simulator)
                    // All corresponding C setters above returned SPEECH_OK and synthesis succeeded.
                    self.lastSuccessfulVoice = ["engine":"IRODORI", "uuid":voiceIdentifier ?? "irodori", "voiceSHA256":resolvedInput.voiceSHA256, "modelSHA256":resolvedInput.modelSHA256, "nativeVoice":voiceName, "wavSHA256":IrodoriVoiceAssetStore.digest(wav),
                        "generation":String(generation != nil), "seed":String(generation?.seed ?? 1), "steps":String(generation?.steps ?? resolvedInput.playbackSteps),
                        "speed":generation?.speed.map(String.init(describing:)) ?? "runtime-default",
                        "captionWeight":generation?.captionWeight.map(String.init(describing:)) ?? "not-set",
                        "captionSHA256":IrodoriVoiceAssetStore.digest(Data(resolvedInput.instructions.utf8))]
                    #endif
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    self.record(["event": "synthesis", "characters": text.count, "generation_seconds": elapsed, "model_load_seconds": loadSeconds, "audio_seconds": Double(pcm.count)/self.sampleRate, "model": capturedConfig.model])
                    AppInformationLogger.AddLog(message: String(format: NSLocalizedString("IrodoriL10n_Irodori_TTS_synthesis_2f_s_audio_2f_s_thermal_state_d", value: "Irodori-TTS: synthesis %.2f s / audio %.2f s / thermal state %d", comment: "Irodori and AI interface"), elapsed, Double(pcm.count)/self.sampleRate, ProcessInfo.processInfo.thermalState.rawValue), isForDebug: true)
                    #if DEBUG
                    print("[IrodoriFlow] runtime.end id=\(flowID) result=success seconds=\(ProcessInfo.processInfo.systemUptime - flowStarted)")
                    #endif
                    let recipe = generation.flatMap { Self.generationRecipe(parameters: $0, input: resolvedInput, model: self.model, modelBytes: recipeModelBytes, nativeTexts: chunks.map(\.text)) }
                    continuation.resume(returning: GeneratedAudio(audio: wav, recipe: recipe))
                } catch {
                    #if DEBUG
                    print("[IrodoriFlow] runtime.end id=\(flowID) result=\(error is CancellationError ? "cancel" : "error") type=\(type(of: error)) foreground=\(self.canGenerate)")
                    #endif
                    IrodoriAllocationTrace.emit("runtime.failure", request: allocationRequestID, owner: allocationOwner, model: resolvedInput.modelSHA256, modelBytes: allocationBytes, detail: "stage=\(allocationStage) error_type=\(String(describing: type(of: error))) loaded=\(self.model != nil)")
                    self.record(["event": "error", "message": error.localizedDescription])
                    continuation.resume(throwing: error)
                }
            }
        }
        }, onCancel: {
            #if DEBUG
            print("[IrodoriFlow] runtime.cancel id=\(flowID) t=\(Date().timeIntervalSince1970) active=\(self.hasActiveRequest) foreground=\(self.canGenerate)")
            #endif
            cancellation.cancel()
            self.cancel()
        })
    }

    private static let captionCPUCheckpoint: NSIrodoriCPUCheckpoint = { raw in
        guard let raw else { return 1 }
        return Unmanaged<IrodoriCancellation>.fromOpaque(raw).takeUnretainedValue().isCancelled ? 1 : 0
    }

    /// Runs only under the app's Irodori ownership lease, discarding resident playback
    /// weights before loading Q4_K or the stand-alone encoder.
    private func withSE2ForegroundVoiceCPU<T: Sendable>(
        _ operation: @escaping @Sendable (IrodoriCancellation) throws -> T
    ) async throws -> T {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        guard Self.isCPUOnlyPlaybackDevice else { throw IrodoriAssetFailure(code: "model") }
        try Task.checkCancellation()
        let cancellation = IrodoriCancellation()
        let revision = IrodoriConfiguration.current.revision
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.lock.lock()
                    self.cpuCancellation = cancellation
                    if !self.foreground { cancellation.cancel() }
                    self.lock.unlock()
                    defer {
                        self.lock.lock()
                        self.cpuCancellation = nil
                        self.lock.unlock()
                    }
                    do {
                        try cancellation.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        self.freeModel()
                        let result = try operation(cancellation)
                        try cancellation.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        guard self.canGenerate, IrodoriConfiguration.current.revision == revision else { throw CancellationError() }
                        continuation.resume(returning: result)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { cancellation.cancel() })
    }

    static func validateSE2CaptionParameters(_ generation: IrodoriVoiceGenerationParameters, pddSteps: Int? = nil) throws {
        try generation.validate()
        guard !generation.caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (pddSteps.map { Int64($0) == generation.steps } ?? (8...40).contains(generation.steps)), generation.speed == nil, generation.captionWeight == nil else {
            throw IrodoriFailure(message: NSLocalizedString("IrodoriVoice_CheckFields", comment: ""))
        }
    }

    private static func checkVoiceCPU(_ status: NSIrodoriCPUStatus, cancellation: IrodoriCancellation) throws {
        try cancellation.check()
        if status == NSIrodoriCPUCancelled { throw CancellationError() }
        guard status == NSIrodoriCPUOK else {
            throw IrodoriFailure(message: String(format: NSLocalizedString("IrodoriSE2CPUVoiceError", comment: ""),
                                                 Int(status.rawValue)))
        }
    }

    func generateSE2CaptionVoiceCPU(_ generation: IrodoriVoiceGenerationParameters, modelURL: URL, pddSteps: Int? = nil) async throws -> Data {
        try Self.validateSE2CaptionParameters(generation, pddSteps: pddSteps)
        return try await withSE2ForegroundVoiceCPU { cancellation in
            let started = ProcessInfo.processInfo.systemUptime
            let context = Unmanaged.passUnretained(cancellation).toOpaque()
            var engine: OpaquePointer?
            defer { nsirodori_cpu_close(engine) }
            let load = modelURL.path.withCString { nsirodori_cpu_open($0, &engine) }
            try Self.checkVoiceCPU(load, cancellation: cancellation)
            var plan: OpaquePointer?
            defer { nsirodori_cpu_discard(plan) }
            let prepared = generation.caption.withCString { caption in
                generation.text.withCString { text in
                    nsirodori_cpu_prepare_caption(engine, caption, text, UInt64(generation.seed),
                        pddSteps == nil ? Int32(generation.steps) : 0, Self.captionCPUCheckpoint, context, &plan)
                }
            }
            try Self.checkVoiceCPU(prepared, cancellation: cancellation)
            var samples: UnsafeMutablePointer<Float>?
            var count = 0
            defer { nsirodori_cpu_free_pcm(samples) }
            let rendered = ActivityIndicatorManager.withSynthesis {
                nsirodori_cpu_render(engine, plan, Self.captionCPUCheckpoint, context, &samples, &count)
            }
            try Self.checkVoiceCPU(rendered, cancellation: cancellation)
            guard let samples, count > 0, count <= 30 * 48_000 else { throw IrodoriAssetFailure(code: "format") }
            let wav = try Self.referenceWav(Array(UnsafeBufferPointer(start: samples, count: count)), rate: 48_000)
            self.record(["event": "se2_caption_cpu_synthesis", "wall_seconds": ProcessInfo.processInfo.systemUptime - started,
                         "audio_seconds": Double(count) / 48_000, "steps": generation.steps])
            return wav
        }
    }

    func encodeSE2VoiceCPU(modelURL: URL, reference: URL, destination: URL) async throws {
        try await withSE2ForegroundVoiceCPU { cancellation in
            let started = ProcessInfo.processInfo.systemUptime
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw IrodoriAssetFailure(code: "immutable") }
            var completed = false
            defer { if !completed { try? FileManager.default.removeItem(at: destination) } }
            let context = Unmanaged.passUnretained(cancellation).toOpaque()
            let result = modelURL.path.withCString { model in
                reference.path.withCString { wav in
                    destination.path.withCString { output in
                        nsirodori_cpu_make_voice(model, wav, output, Self.captionCPUCheckpoint, context)
                    }
                }
            }
            try Self.checkVoiceCPU(result, cancellation: cancellation)
            _ = try IrodoriVoiceCompatibility(metadata: IrodoriGGUF.read(destination, voice: true))
            completed = true
            self.record(["event": "se2_caption_cpu_encode", "wall_seconds": ProcessInfo.processInfo.systemUptime - started])
        }
    }

    /// Caller holds the same native-model lease as playback. The encoder call has no
    /// native cancellation API; cancellation discards its output when it returns.
    func makeVoiceWithOwnedModel(reference: URL, destination: URL) async throws {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let config = IrodoriConfiguration.current
        let cancellation = IrodoriCancellation()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    var finished = false
                    var ownsDestination = false
                    defer { if !finished && ownsDestination { try? FileManager.default.removeItem(at: destination) } }
                    do {
                        try cancellation.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        guard self.canGenerate, !config.model.isEmpty,
                              !FileManager.default.fileExists(atPath: destination.path) else { throw IrodoriAssetFailure(code: "model") }
                        ownsDestination = true
                        var params: OpaquePointer?
                        try irodoriChecked(speech_load_params_new(&params))
                        defer { speech_load_params_free(params) }
                        try irodoriChecked(speech_load_params_set_device(params, self.testingCPU ? "cpu" : "gpu"))
                        try irodoriChecked(speech_load_params_set_warmup(params, 0))
                        try autoreleasepool {
                            try irodoriChecked(speech_voice_make(IrodoriConfiguration.directory.appendingPathComponent(config.model).path, reference.path, destination.path, params))
                        }
                        try cancellation.check()
                        try StorefrontFeaturePolicy.requireOptionalFeatures()
                        guard self.canGenerate, config.revision == IrodoriConfiguration.current.revision else { throw CancellationError() }
                        finished = true; continuation.resume()
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { cancellation.cancel(); self.cancel() })
    }

    static func referenceWav(_ pcm: [Float], rate: Double) throws -> Data {
        guard !pcm.isEmpty, pcm.allSatisfy(\.isFinite), rate.isFinite, rate >= 8000, rate <= 192000,
              pcm.count <= 30 * Int(rate) else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Generated_audio_is_empty_non_finite_or_longer_than_30_seconds_Shorte", value: "Generated audio is empty, non-finite, or longer than 30 seconds. Shorten the preview text.", comment: "Irodori and AI interface")) }
        let bytes = pcm.count * 4
        var result = Data()
        func number<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { result.append(contentsOf: $0) }
        }
        result.append(Data("RIFF".utf8)); number(UInt32(bytes + 36)); result.append(Data("WAVEfmt ".utf8))
        number(UInt32(16)); number(UInt16(3)); number(UInt16(1)); number(UInt32(rate))
        number(UInt32(rate) * 4); number(UInt16(4)); number(UInt16(32))
        result.append(Data("data".utf8)); number(UInt32(bytes))
        for value in pcm { number(value.bitPattern) }
        return result
    }

    #if targetEnvironment(simulator)
    static var supportsCPUTest: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
    /// A scoped test backend; release builds cannot enable this path.
    func withCPUForTesting<T>(_ operation: () async throws -> T) async throws -> T {
        #if DEBUG
        await setTestingCPU(true)
        do {
            let result = try await operation()
            await setTestingCPU(false)
            return result
        } catch {
            await setTestingCPU(false)
            throw error
        }
        #else
        throw IrodoriFailure(message: "CPU test backend requires a DEBUG simulator build")
        #endif
    }
    #if DEBUG
    private func setTestingCPU(_ value: Bool) async {
        await withCheckedContinuation { continuation in
            queue.async { self.testingCPU = value; continuation.resume() }
        }
    }
    #endif
    #endif
    private func freeModel() {
        if let cpuModel { nsirodori_cpu_close(cpuModel) }
        cpuModel = nil; loadedCPUModel = ""
        if model != nil {
            // Drain temporary Objective-C/Metal objects before handing ownership on.
            autoreleasepool { speech_model_free(model) }
            modelUnloads += 1
        }
        model = nil; loadedModel = ""; voiceNames.removeAll()
    }
    /// Queue ordering guarantees that no request can still be using the pointer.
    func unloadModel() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.freeModel()
                self.record(["event": "model_unloaded", "loads": self.modelLoads, "unloads": self.modelUnloads])
                continuation.resume()
            }
        }
    }
    func removeModelFileIfUnused(_ url: URL, sha256: String, operation: @escaping @Sendable () throws -> Void) async throws {
        guard !hasActiveRequest else { throw IrodoriModelCatalog.Failure.busy }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard self.loadedModel != sha256, self.loadedCPUModel != sha256 else { throw IrodoriModelCatalog.Failure.busy }
                    let selected = IrodoriConfiguration.directory.appendingPathComponent(IrodoriConfiguration.current.model).resolvingSymlinksInPath()
                    guard selected != url.resolvingSymlinksInPath() else { throw IrodoriModelCatalog.Failure.busy }
                    try operation(); continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    struct ModelSnapshot: Sendable { let loaded: Bool; let loads: Int; let unloads: Int; let voices: Int }
    func modelSnapshot() async -> ModelSnapshot {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: ModelSnapshot(loaded: self.model != nil, loads: self.modelLoads, unloads: self.modelUnloads, voices: self.voiceNames.count)) }
        }
    }
    private func beginMonitoring() {
        record(["event": "begin"])
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.record(["event": "sample"]) }
        monitor = timer; timer.resume()
    }
    func record(_ values: [String: Any]) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        var record = values
        record["measurement_session"] = measurementSession
        record["schema_version"] = 2
        record["date"] = ISO8601DateFormatter().string(from: Date())
        record["thermal_state"] = ProcessInfo.processInfo.thermalState.rawValue
        record["foreground"] = canGenerate
        if status == KERN_SUCCESS { record["memory_mib"] = Double(info.phys_footprint) / 1048576 }
        logLock.lock(); defer { logLock.unlock() }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let seconds = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
            let now = ProcessInfo.processInfo.systemUptime
            if let last = lastCPUSample, now - last.time >= 0.1 { record["cpu_percent"] = 100 * (seconds - last.seconds) / (now - last.time) }
            lastCPUSample = (now, seconds)
        }
        if let data = try? JSONSerialization.data(withJSONObject: record), let handle = try? FileHandle(forWritingTo: Self.measurementsURL) {
            defer { try? handle.close() }; try? handle.seekToEnd(); try? handle.write(contentsOf: data + Data([10]))
        }
    }
    static var measurementsURL: URL {
        let url = IrodoriConfiguration.directory.appendingPathComponent("measurements.jsonl")
        try? FileManager.default.createDirectory(at: IrodoriConfiguration.directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        return url
    }
    // Keep the existing 24 kHz PCM16 duration accounting and compression pipeline.
    static func wav(_ pcm: [Float], rate: Double) throws -> Data {
        guard !pcm.isEmpty,
              let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
              let source = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(pcm.count)),
              let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(ceil(Double(pcm.count)*24000/rate)+1024)) else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_start_Irodori_TTS_audio_conversion", value: "Could not start Irodori-TTS audio conversion.", comment: "Irodori and AI interface")) }
        source.frameLength = AVAudioFrameCount(pcm.count)
        pcm.withUnsafeBufferPointer { source.floatChannelData![0].update(from: $0.baseAddress!, count: pcm.count) }
        var supplied = false; var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .endOfStream; return nil }
            supplied = true; state.pointee = .haveData; return source
        }
        guard status != .error else { throw error ?? IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Irodori_TTS_audio_conversion_failed", value: "Irodori-TTS audio conversion failed.", comment: "Irodori and AI interface")) }
        let count = Int(output.frameLength)*2
        var data = Data()
        func u16(_ n: UInt16) { var n=n.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        func u32(_ n: UInt32) { var n=n.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8));u32(UInt32(count+36));data.append(Data("WAVEfmt ".utf8));u32(16);u16(1);u16(1);u32(24000);u32(48000);u16(2);u16(16);data.append(Data("data".utf8));u32(UInt32(count));data.append(Data(bytes: output.int16ChannelData![0], count: count));return data
    }
}
#endif

/// Playback callers use this wrapper so unsupported targets keep compiling.
enum IrodoriPlaybackMetrics {
    static func record(style: UInt32, values: [String: Any]) {
        guard style == IrodoriConfiguration.styleID else { return }
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        IrodoriRuntime.shared.record(values)
        #endif
    }
}
