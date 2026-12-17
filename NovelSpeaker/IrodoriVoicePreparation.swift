#if !os(watchOS) && !targetEnvironment(macCatalyst)
import Foundation
import RealmSwift
import AVFoundation

struct IrodoriVoiceGenerationParameters: Equatable, Sendable {
    var caption = ""
    var text = NSLocalizedString("IrodoriL10n_There_is_a_book_I_am_reading_by_the_window", value: "There is a book I am reading by the window.", comment: "Irodori and AI interface")
    var seed: Int64 = 1
    var steps: Int64 = 4
    var speed: Double?
    var captionWeight: Double?
    func validate() throws {
        guard (0...9_007_199_254_740_991).contains(seed), (1...128).contains(steps),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= 80,
              caption.count <= 500,
              speed == nil || (speed!.isFinite && speed! > 0 && speed! <= 10),
              captionWeight == nil || (captionWeight!.isFinite && (0...100).contains(captionWeight!)) else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Enter_1_80_characters_for_preview_text_and_no_more_than_500_for_Capt", value: "Enter 1–80 characters for preview text and no more than 500 for Caption. Keep seed and steps within the displayed ranges.", comment: "Irodori and AI interface")) }
    }
}

struct IrodoriVoiceCapabilities: Equatable, Sendable {
    struct NumberOption: Equatable, Sendable {
        let initial: Double
        let minimum: Double
        let maximum: Double
        func accepts(_ value: Double) -> Bool { value.isFinite && value >= minimum && value <= maximum }
    }
    var speed: NumberOption? = nil
    var captionWeight: NumberOption? = nil
    var defaultSteps: Int = 4
    var requiresDifferentModelForVoiceDesign = false
    let caption: Bool
    let seed: Bool
    let steps: Bool
    let withoutReference: Bool
    var generationModelID: String? = nil
    var fixedSteps: Int? = nil
    var canGenerateWithSteps: Bool { steps || fixedSteps != nil }
    static func validateMainModel(_ source: URL) throws {
        guard source.isFileURL, source.pathExtension.lowercased() == "gguf",
              let size = try FileManager.default.attributesOfItem(atPath:source.path)[.size] as? NSNumber,
              size.uint64Value > 0, size.uint64Value <= 8 * 1024 * 1024 * 1024,
              try IrodoriGGUF.read(source).strings["general.architecture"] == "irodori-tts" else {
            throw IrodoriFailure(message:NSLocalizedString("IrodoriL10n_Select_the_Irodori_TTS_main_model_GGUF_Voice_files_can_be_imported_f", value: "Select the Irodori-TTS main model GGUF. Voice files can be imported from speech settings.", comment: "Irodori and AI interface"))
        }
        _ = try inspect(model:source)
    }
    static func inspect(model: URL) throws -> Self {
        var info: OpaquePointer?
        let status = speech_model_info_open(model.path, &info)
        guard status == SPEECH_OK, let info else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_read_main_model_information_Check_model_settings", value: "Could not read main model information. Check model settings.", comment: "Irodori and AI interface")) }
        defer { speech_model_info_free(info) }
        guard String(cString: speech_model_info_architecture(info)) == "irodori-tts" else { throw IrodoriAssetFailure(code: "model") }
        let voices = (0..<speech_model_info_voice_count(info)).map { String(cString: speech_model_info_voice_name(info, $0)) }
        func option(_ key: speech_option, lower: Double, upper: Double) -> NumberOption? {
            guard speech_model_info_takes(info, key) != 0, speech_model_info_option_steers(info, key) != 0 else { return nil }
            var initial = 0.0, minimum = 0.0, maximum = 0.0; var exclusive: Int32 = 0
            guard speech_model_info_option_default_float(info, key, &initial) == SPEECH_OK,
                  speech_model_info_option_range(info, key, &minimum, &maximum, &exclusive) == SPEECH_OK else { return nil }
            let lo = max(lower, minimum + (exclusive != 0 ? 0.01 : 0))
            let hi = min(upper, maximum)
            guard lo <= initial, initial <= hi else { return nil }
            return .init(initial: initial, minimum: lo, maximum: hi)
        }
        var steps: Int64 = 4
        _ = speech_model_info_option_default_int(info, SPEECH_OPT_STEPS, &steps)
        let metadata = try IrodoriGGUF.read(model)
        let layout = metadata.integers["speech.layout"]
        let modelSteps = metadata.integers["irodori-tts.sampler.default_steps"]
        let fixedSteps = layout == 6 && (modelSteps == 2 || modelSteps == 4) ? modelSteps.map(Int.init) : nil
        let isV5 = layout == 4 || layout == 5 || fixedSteps != nil
        let isV5MF = layout == 5
        let captionKey = isV5 ? SPEECH_OPT_VOICE_CAPTION : SPEECH_OPT_INSTRUCTIONS
        let captionWeightKey = isV5 ? SPEECH_OPT_CFG_SCALE_VOICE_CAPTION : SPEECH_OPT_CFG_SCALE_INSTRUCTIONS
        return Self(speed: option(SPEECH_OPT_SPEED, lower: 0.1, upper: 10),
                    captionWeight: option(captionWeightKey, lower: 0, upper: 100),
                    defaultSteps: fixedSteps ?? (layout == 4 ? IrodoriConfiguration.defaultV5Steps : Int(min(128, max(1, steps)))),
                    requiresDifferentModelForVoiceDesign: isV5MF, caption: speech_model_info_takes(info, captionKey) != 0 && speech_model_info_option_steers(info, captionKey) != 0,
                    seed: speech_model_info_takes(info, SPEECH_OPT_SEED) != 0 && speech_model_info_option_steers(info, SPEECH_OPT_SEED) != 0,
                    steps: speech_model_info_takes(info, SPEECH_OPT_STEPS) != 0 && speech_model_info_option_steers(info, SPEECH_OPT_STEPS) != 0,
                    withoutReference: !isV5MF && voices.contains("none"), fixedSteps: fixedSteps)
    }
}

struct IrodoriPreparedVoice: Sendable {
    let directory: URL
    let voice: URL
    let originalPackage: URL?
    let audition: URL?
    var generationRecipe: IrodoriVoiceGenerationRecipe? = nil
    // When pending, voice is the destination, not a usable reference file.
    var needsVoiceEncoding = false
}

protocol IrodoriVoicePreparing: Sendable {
    func capabilities() async throws -> IrodoriVoiceCapabilities
    func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice
    func audition(voice: URL?, identifier: String?, text: String) async throws -> Data
    func finishVoiceEncoding(_ candidate: IrodoriPreparedVoice) async throws -> IrodoriPreparedVoice
    func cancel()
}

extension IrodoriVoicePreparing {
    func finishVoiceEncoding(_ candidate: IrodoriPreparedVoice) async throws -> IrodoriPreparedVoice {
        guard !candidate.needsVoiceEncoding else { throw IrodoriAssetFailure(code: "format") }
        return candidate
    }
}

final class IrodoriNativeVoicePreparer: IrodoriVoicePreparing, @unchecked Sendable {
    #if DEBUG && targetEnvironment(simulator)
    let testingCPU: Bool
    init(testingCPU: Bool = false) { self.testingCPU = testingCPU }
    #else
    init() {}
    #endif
    func capabilities() async throws -> IrodoriVoiceCapabilities {
        let config = IrodoriConfiguration.current
        guard !config.model.isEmpty else { throw IrodoriAssetFailure(code: "model") }
        if IrodoriRuntime.isCPUOnlyPlaybackDevice, let entry = await selectedPDDEntry(configuration: config),
           let steps = entry.pddSteps {
            return .init(defaultSteps: steps, caption: true, seed: true, steps: false, withoutReference: true,
                         generationModelID: config.model, fixedSteps: steps)
        }
        if IrodoriRuntime.isCPUOnlyPlaybackDevice, let entry = IrodoriModelCatalog.pinnedVoiceDesignCPUEntry,
           await IrodoriModelInstaller.shared.installed(entry) != nil {
            // The CPU probe uses fixed native conditioning defaults and exposes no unsupported sliders.
            return .init(defaultSteps: IrodoriConfiguration.defaultV5Steps, caption: true, seed: true,
                         steps: true, withoutReference: true, generationModelID: "cpu-voice-design:" + entry.sha256)
        }
        return try await Task.detached(priority: .utility) {
            var capabilities = try IrodoriVoiceCapabilities.inspect(model: IrodoriConfiguration.directory.appendingPathComponent(config.model))
            capabilities.generationModelID = config.model
            return capabilities
        }.value
    }
    private func selectedPDDEntry(configuration: IrodoriConfiguration) async -> IrodoriModelCatalog.Entry? {
        await IrodoriModelInstaller.shared.selectedPDDEntry(path: configuration.model)
    }
    private func withBackend<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        #if DEBUG && targetEnvironment(simulator)
        if testingCPU { return try await IrodoriRuntime.shared.withCPUForTesting(operation) }
        #endif
        return try await operation()
    }
    func prepare(source: URL?, generation: IrodoriVoiceGenerationParameters?, directory: URL) async throws -> IrodoriPreparedVoice {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        return try await withBackend {
            try await VoicevoxCore.shared.withIrodoriVoicePreparation {
                let fm = FileManager.default
                let scoped = source?.startAccessingSecurityScopedResource() ?? false
                defer { if scoped { source?.stopAccessingSecurityScopedResource() } }
                try Task.checkCancellation()
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                var finished = false
                defer { if !finished { try? fm.removeItem(at: directory) } }
                let voice = directory.appendingPathComponent("voice.gguf")
                let model = IrodoriConfiguration.current
                guard !model.model.isEmpty else { throw IrodoriAssetFailure(code: "model") }
                if let source, source.pathExtension.lowercased() == "gguf" {
                    let metadata = try IrodoriGGUF.read(source, voice: true)
                    let binding = try IrodoriVoiceCompatibility(metadata: metadata)
                    let main = try IrodoriGGUF.read(IrodoriConfiguration.directory.appendingPathComponent(model.model))
                    guard binding.accepts(model: main, runtime: IrodoriVoiceAssetStore.runtimeVersion) else { throw IrodoriAssetFailure(code: "incompatible") }
                    let expected = try IrodoriVoiceAssetStore.streamHash(source, maximum: IrodoriVoiceAssetStore.maximumVoiceBytes)
                    try fm.copyItem(at: source, to: voice)
                    guard try IrodoriVoiceAssetStore.streamHash(voice, maximum: IrodoriVoiceAssetStore.maximumVoiceBytes) == expected,
                          try IrodoriVoiceCompatibility(metadata: IrodoriGGUF.read(voice, voice: true)) == binding else { throw IrodoriAssetFailure(code: "corrupt") }
                    finished = true
                    return IrodoriPreparedVoice(directory: directory, voice: voice, originalPackage: nil, audition: nil)
                }
                let wav = directory.appendingPathComponent("reference.wav")
                var generationRecipe: IrodoriVoiceGenerationRecipe?
                if let generation, IrodoriRuntime.isCPUOnlyPlaybackDevice {
                    let selected = await self.selectedPDDEntry(configuration: model)
                    guard let entry = selected ?? IrodoriModelCatalog.pinnedVoiceDesignCPUEntry else { throw IrodoriAssetFailure(code: "model") }
                    let designModel = try await IrodoriModelInstaller.shared.verifyInstalled(entry)
                    let audio = try await IrodoriRuntime.shared.generateSE2CaptionVoiceCPU(generation, modelURL: designModel, pddSteps: entry.pddSteps)
                    try Task.checkCancellation()
                    try audio.write(to: wav, options: .atomic)
                } else if let generation {
                    try generation.validate()
                    let caps = try IrodoriVoiceCapabilities.inspect(model: IrodoriConfiguration.directory.appendingPathComponent(model.model))
                    guard generation.speed == nil || caps.speed?.accepts(generation.speed!) == true,
                          generation.captionWeight == nil || caps.captionWeight?.accepts(generation.captionWeight!) == true else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_This_model_does_not_support_the_specified_generation_settings", value: "This model does not support the specified generation settings.", comment: "Irodori and AI interface")) }
                    guard caps.withoutReference, caps.seed, caps.canGenerateWithSteps, generation.caption.isEmpty || caps.caption else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_This_model_does_not_support_the_specified_reference_audio_generation", value: "This model does not support the specified reference audio generation.", comment: "Irodori and AI interface")) }
                    let generated = try await IrodoriRuntime.shared.generateVoiceSourceWithOwnedModel(generation)
                    generationRecipe = generated.recipe
                    try Task.checkCancellation(); try generated.audio.write(to: wav, options: .atomic)
                } else if source == nil { throw IrodoriAssetFailure(code: "missing") }
                let package = directory.appendingPathComponent("original")
                _ = try IrodoriReferenceAudioStore.importAudio(source: generation == nil ? source! : wav, destination: package)
                let canonical = directory.appendingPathComponent("canonical.wav")
                _ = try IrodoriReferenceAudioStore.materialize(package: package, destination: canonical)
                if IrodoriRuntime.isCPUOnlyPlaybackDevice, generation != nil {
                    try Task.checkCancellation()
                    finished = true
                    return IrodoriPreparedVoice(directory: directory, voice: voice, originalPackage: package,
                                                audition: canonical, needsVoiceEncoding: true)
                }
                if IrodoriRuntime.isCPUOnlyPlaybackDevice {
                    try await self.encodeSE2Reference(canonical, destination: voice, configuration: model)
                } else {
                    try await IrodoriRuntime.shared.makeVoiceWithOwnedModel(reference: canonical, destination: voice)
                }
                _ = try IrodoriGGUF.read(voice, voice: true)
                try Task.checkCancellation()
                finished = true
                return IrodoriPreparedVoice(directory: directory, voice: voice, originalPackage: package, audition: canonical, generationRecipe: generationRecipe)
            }
        }
    }
    private func encodeSE2Reference(_ reference: URL, destination: URL, configuration: IrodoriConfiguration) async throws {
        let input = try IrodoriVoiceAssetStore.shared.resolve(configuration: configuration, includeBundledDefault: false)
        let signed = input.pdd ? await IrodoriModelInstaller.shared.signedPlaybackEntry(
            forHash: input.modelSHA256, selectedPath: configuration.model) : nil
        let isPDD = IrodoriRuntime.pddSteps(modelSHA256: input.modelSHA256) != nil || signed?.pddSteps != nil
        guard isPDD || input.modelSHA256 == IrodoriRuntime.mfCPUModelSHA256 else { throw IrodoriAssetFailure(code: "model") }
        try await IrodoriRuntime.shared.encodeSE2VoiceCPU(modelURL: input.model, reference: reference, destination: destination)
    }

    func finishVoiceEncoding(_ candidate: IrodoriPreparedVoice) async throws -> IrodoriPreparedVoice {
        guard candidate.needsVoiceEncoding else { return candidate }
        guard IrodoriRuntime.isCPUOnlyPlaybackDevice, let reference = candidate.audition else { throw IrodoriAssetFailure(code: "format") }
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        return try await VoicevoxCore.shared.withIrodoriVoicePreparation {
            // Publish only after successful encoding and final foreground/cancellation checks.
            let staged = candidate.directory.appendingPathComponent("pending-" + UUID().uuidString + ".gguf")
            defer { try? FileManager.default.removeItem(at: staged) }
            try await self.encodeSE2Reference(reference, destination: staged, configuration: .current)
            try Task.checkCancellation()
            try StorefrontFeaturePolicy.requireOptionalFeatures()
            _ = try IrodoriGGUF.read(staged, voice: true)
            if FileManager.default.fileExists(atPath: candidate.voice.path) {
                _ = try FileManager.default.replaceItemAt(candidate.voice, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: candidate.voice)
            }
            var result = candidate
            result.needsVoiceEncoding = false
            return result
        }
    }

    func audition(voice: URL?, identifier: String?, text: String) async throws -> Data {
        return try await withBackend {
            try await VoicevoxCore.shared.withIrodoriVoicePreparation {
                try await IrodoriRuntime.shared.auditionWithOwnedModel(text: text, voiceIdentifier: identifier,
                                                                       referenceOverride: voice)
            }
        }
    }
    func cancel() { IrodoriRuntime.shared.cancel() }
}
struct IrodoriMediaInput: Sendable {
    let directory: URL
    let source: URL
    let duration: Double
    let name: String
}

/// Decodes only a user-selected local clip. No model, Realm or cloud access.
enum IrodoriMediaImporter {
    static let maximumSeconds = 120.0
    static func inspect(source: URL) async throws -> IrodoriMediaInput {
        guard source.isFileURL else { throw IrodoriFailure(message:NSLocalizedString("IrodoriL10n_Select_a_file_stored_on_this_device", value: "Select a file stored on this device.", comment: "Irodori and AI interface")) }
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("IrodoriMedia-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: directory) } }
        let scoped = source.startAccessingSecurityScopedResource(); defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let copy = directory.appendingPathComponent("input." + source.pathExtension)
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        guard fm.createFile(atPath: copy.path, contents: nil) else { throw IrodoriAssetFailure(code: "missing") }
        let output = try FileHandle(forWritingTo: copy); defer { try? output.close() }
        var bytes = 0
        while let data = try input.read(upToCount: 65536), !data.isEmpty {
            try Task.checkCancellation(); bytes += data.count
            guard bytes <= 512 * 1024 * 1024 else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Files_up_to_512_MB_can_be_imported", value: "Files up to 512 MB can be imported.", comment: "Irodori and AI interface")) }
            try output.write(contentsOf: data)
        }
        try output.synchronize()
        let duration: Double
        if let wave = try? IrodoriReferenceAudioStore.waveDuration(copy) { duration = wave }
        else if ["wav","wave"].contains(source.pathExtension.lowercased()) { duration = try IrodoriReferenceAudioStore.waveDuration(copy) }
        else {
            let asset = AVURLAsset(url: copy, options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
            let protected = try await asset.load(.hasProtectedContent)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard !protected, !tracks.isEmpty else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_This_file_contains_no_audio_that_can_be_imported", value: "This file contains no audio that can be imported.", comment: "Irodori and AI interface")) }
            guard tracks.count == 1 else { throw IrodoriFailure(message:NSLocalizedString("IrodoriL10n_This_file_contains_multiple_audio_tracks_Import_a_file_with_only_the", value: "This file contains multiple audio tracks. Import a file with only the track you want to use.", comment: "Irodori and AI interface")) }
            duration = try await asset.load(.duration).seconds
        }
        guard duration.isFinite, duration > 0, duration <= 24 * 3600 else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Could_not_determine_audio_duration", value: "Could not determine audio duration.", comment: "Irodori and AI interface")) }
        try Task.checkCancellation(); complete = true
        return .init(directory: directory, source: copy, duration: duration, name: proposedName(source))
    }
    static func proposedName(_ source: URL) -> String {
        let name = source.lastPathComponent.replacingOccurrences(of: ".voice.gguf", with: "", options: .caseInsensitive)
        let value = name == source.lastPathComponent ? source.deletingPathExtension().lastPathComponent : name
        return String(value.prefix(100)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NSLocalizedString("IrodoriL10n_New_voice", value: "New voice", comment: "Irodori and AI interface") : String(value.prefix(100))
    }
    static func validate(start: Double, end: Double, duration: Double) throws {
        guard start.isFinite, end.isFinite, duration.isFinite, start >= 0, end > start,
              end <= duration + 0.001, end - start <= maximumSeconds else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Specify_start_and_end_within_the_audio_The_import_range_is_limited_t", value: "Specify start and end within the audio. The import range is limited to 120 seconds.", comment: "Irodori and AI interface")) }
    }
    static func extract(_ input: IrodoriMediaInput, start: Double, end: Double, destination: URL) throws {
        try validate(start: start, end: end, duration: input.duration)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw IrodoriAssetFailure(code: "immutable") }
        if (try? IrodoriReferenceAudioStore.waveDuration(input.source)) != nil {
            try IrodoriReferenceAudioStore.trimWave(source: input.source, destination: destination, start: start, end: end)
            return
        }
        let asset = AVURLAsset(url: input.source, options:[AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard let track = asset.tracks(withMediaType: .audio).first, !asset.hasProtectedContent else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_Audio_from_this_file_cannot_be_imported", value: "Audio from this file cannot be imported.", comment: "Irodori and AI interface")) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey:kAudioFormatLinearPCM, AVSampleRateKey:48000, AVNumberOfChannelsKey:1, AVLinearPCMBitDepthKey:32, AVLinearPCMIsFloatKey:true, AVLinearPCMIsNonInterleaved:false])
        guard reader.canAdd(output) else { throw IrodoriFailure(message: NSLocalizedString("IrodoriL10n_This_audio_format_cannot_be_decoded", value: "This audio format cannot be decoded.", comment: "Irodori and AI interface")) }
        reader.add(output); reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48000), end: CMTime(seconds: end, preferredTimescale: 48000))
        guard reader.startReading() else { throw reader.error ?? IrodoriAssetFailure(code: "format") }
        defer { reader.cancelReading() }
        let fm = FileManager.default
        guard fm.createFile(atPath: destination.path, contents: Data(repeating: 0, count: 44)) else { throw IrodoriAssetFailure(code: "missing") }
        var complete = false; defer { if !complete { try? fm.removeItem(at: destination) } }
        let file = try FileHandle(forWritingTo: destination); defer { try? file.close() }; try file.seekToEnd()
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw IrodoriAssetFailure(code: "format") }
            let size = CMBlockBufferGetDataLength(block)
            guard size > 0, size % 4 == 0, size <= 4 * 1024 * 1024, count + size <= Int(maximumSeconds * 48000 * 4) + 65536 else { throw IrodoriAssetFailure(code: "format") }
            var data = Data(count: size)
            let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }
            guard status == kCMBlockBufferNoErr else { throw IrodoriAssetFailure(code: "format") }
            try data.withUnsafeBytes { bytes in
                for i in stride(from: 0, to: size, by: 4) { guard bytes.loadUnaligned(fromByteOffset: i, as: Float.self).isFinite else { throw IrodoriAssetFailure(code: "corrupt") } }
            }
            try file.write(contentsOf: data); count += size
        }
        guard reader.status == .completed, count > 0 else { throw reader.error ?? IrodoriAssetFailure(code: "format") }
        var header = Data()
        func n<T: FixedWidthInteger>(_ number: T) { var number = number.littleEndian; withUnsafeBytes(of: &number) { header.append(contentsOf: $0) } }
        header.append(Data("RIFF".utf8)); n(UInt32(count + 36)); header.append(Data("WAVEfmt ".utf8)); n(UInt32(16)); n(UInt16(3)); n(UInt16(1)); n(UInt32(48000)); n(UInt32(192000)); n(UInt16(4)); n(UInt16(32)); header.append(Data("data".utf8)); n(UInt32(count))
        try file.seek(toOffset: 0); try file.write(contentsOf: header); try file.synchronize(); complete = true
    }
}

#endif
