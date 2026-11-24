import Foundation
import AudioToolbox
import Compression
import CryptoKit

/// A local immutable reference-audio package. Call these synchronous streaming
/// methods from a worker task. No Realm, cloud, playback or model side effects.
enum IrodoriReferenceAudioStore {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    struct Limits {
        var maximumBytes: UInt64 = 256 * 1024 * 1024
        var maximumSeconds: Double = 600
        var maximumChannels: UInt16 = 8
        var maximumSampleRate: UInt32 = 192000
    }
    enum Phase: String { case copy, analyze, quantize, compress, verify, publish, materialize }
    struct Control {
        var isCancelled: () -> Bool = { Task.isCancelled }
        var progress: (Phase, UInt64, UInt64) -> Void = { _, _, _ in }
        func check() throws { if Task.isCancelled || isCancelled() { throw CancellationError() } }
        func report(_ phase: Phase, _ done: UInt64, _ total: UInt64) throws {
            progress(phase, done, total); try check()
        }
    }
    struct Format: Codable, Equatable {
        let sampleRate: UInt32
        let channels: UInt16
        let bits: UInt16
        let floatingPoint: Bool
        var alignment: Int { Int(channels) * Int(bits / 8) }
    }
    enum Storage: String, Codable { case wav, alac, lzfse
        var filename: String {
            switch self { case .wav: return "audio.wav"; case .alac: return "audio.m4a"; case .lzfse: return "audio.wav.lzfse" }
        }
    }
    struct Manifest: Codable {
        let version: Int
        let originalFileSHA256: String
        let originalBytes: UInt64
        let inputFormat: Format
        let canonicalFormat: Format
        let frames: UInt64
        let pcmSHA256: String
        let canonicalFileSHA256: String
        let canonicalFileBytes: UInt64
        let storage: Storage
        let payloadSHA256: String
        let payloadBytes: UInt64
        let decision: String
        let maximumAbsoluteError: Double
        let maximumBlockRelativeRMSError: Double
        let warnings: [String]
        let quantizationPolicy: String
        var quantizationApplied: Bool { decision == "float32_to_int24" }
        // Stored threshold metrics describe the candidate quantizer, even if rejected.
        var appliedMaximumAbsoluteError: Double { quantizationApplied ? maximumAbsoluteError : 0 }
    }
    private struct Wave {
        let format: Format
        let offset: UInt64
        let count: UInt64
        var frames: UInt64 { count / UInt64(format.alignment) }
    }
    private struct Analysis {
        var eligible = true
        var reason = "integer_pcm_unchanged"
        var maxError = 0.0
        var relative = 0.0
    }
    private static let blockFrames = 4096
    static let halfInt24LSB = 1.0 / 16777216.0
    static let maximumRelativeRMSError = 0.0001 // 80 dB error-to-signal amplitude margin.

    static func waveDuration(_ source: URL) throws -> Double {
        let wave = try parse(source, limits: Limits())
        return Double(wave.frames) / Double(wave.format.sampleRate)
    }
    /// Copies only whole PCM frames, preserving integer/float precision and channel count.
    static func trimWave(source: URL, destination: URL, start: Double, end: Double, control: Control = Control()) throws {
        let wave = try parse(source, limits: Limits())
        let duration = Double(wave.frames) / Double(wave.format.sampleRate)
        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration + 0.001 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_audio_range_is_invalid", value: "The audio range is invalid.", comment: "Irodori and AI interface")) }
        let first = UInt64((start * Double(wave.format.sampleRate)).rounded(.down))
        let last = min(wave.frames, UInt64((end * Double(wave.format.sampleRate)).rounded(.down)))
        guard last > first else { throw Failure(message: NSLocalizedString("IrodoriL10n_There_is_no_audio_in_the_selected_range", value: "There is no audio in the selected range.", comment: "Irodori and AI interface")) }
        let output = try create(destination); defer { try? output.close() }
        var complete = false; defer { if !complete { try? FileManager.default.removeItem(at: destination) } }
        if first == 0, last == wave.frames {
            try output.close(); try FileManager.default.removeItem(at: destination)
            try copy(source, destination, limit: Limits().maximumBytes, control: control)
            _ = try analyze(destination, wave: parse(destination, limits: Limits()), control: control, checkPrecision: false)
            complete = true; return
        }
        try output.write(contentsOf: header(format: wave.format, frames: last - first))
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        try input.seek(toOffset: wave.offset + first * UInt64(wave.format.alignment))
        var left = (last - first) * UInt64(wave.format.alignment)
        while left > 0 {
            try control.check()
            let data = try exact(input, count: Int(min(left, 65536)))
            try output.write(contentsOf: data); left -= UInt64(data.count)
        }
        if (last - first) * UInt64(wave.format.alignment) & 1 != 0 { try output.write(contentsOf:Data([0])) }
        _ = try analyze(destination, wave: parse(destination, limits: Limits()), control: control, checkPrecision: false)
        complete = true
    }

    static func importAudio(source: URL, destination: URL, limits: Limits = Limits(), control: Control = Control()) throws -> Manifest {
        try control.check()
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_destination_already_exists", value: "The destination already exists.", comment: "Irodori and AI interface")) }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".reference-" + UUID().uuidString + ".partial", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let snapshot = stage.appendingPathComponent("source.wav")
        let resolvedSource = source.resolvingSymlinksInPath()
        let initial = try fm.attributesOfItem(atPath: resolvedSource.path)
        guard initial[.type] as? FileAttributeType == .typeRegular else { throw Failure(message: NSLocalizedString("IrodoriL10n_Select_a_regular_audio_file", value: "Select a regular audio file.", comment: "Irodori and AI interface")) }
        guard let originalSize = initial[.size] as? NSNumber, originalSize.uint64Value <= limits.maximumBytes else { throw Failure(message: NSLocalizedString("IrodoriL10n_Reference_audio_exceeds_the_import_limit", value: "Reference audio exceeds the import limit.", comment: "Irodori and AI interface")) }
        try copy(resolvedSource, snapshot, limit: limits.maximumBytes, control: control)
        let after = try fm.attributesOfItem(atPath: resolvedSource.path)
        guard initial[.size] as? NSNumber == after[.size] as? NSNumber,
              initial[.modificationDate] as? Date == after[.modificationDate] as? Date,
              initial[.systemFileNumber] as? NSNumber == after[.systemFileNumber] as? NSNumber else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_source_audio_changed_during_import", value: "The source audio changed during import.", comment: "Irodori and AI interface")) }
        guard try size(snapshot) == originalSize.uint64Value else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_source_audio_length_changed_during_import", value: "The source audio length changed during import.", comment: "Irodori and AI interface")) }
        let wave = try parse(snapshot, limits: limits)
        let originalHash = try hashFile(snapshot, control: control)
        let analysis = try analyze(snapshot, wave: wave, control: control)
        var canonical = snapshot
        if wave.format.floatingPoint && wave.format.bits == 32 && analysis.eligible {
            canonical = stage.appendingPathComponent("canonical.wav")
            try quantize(snapshot, wave: wave, destination: canonical, control: control)
        }
        let canonicalWave = try parse(canonical, limits: limits)
        let pcmHash = try hashPCM(canonical, wave: canonicalWave, control: control)
        let canonicalHash = try hashFile(canonical, control: control)
        let canonicalSize = try size(canonical)
        if canonical != snapshot { try fm.removeItem(at: snapshot) }
        var candidates: [(Storage, URL)] = [(.wav, canonical)]
        var warnings: [String] = []
        if !canonicalWave.format.floatingPoint && canonicalWave.format.bits >= 16 {
            let alac = stage.appendingPathComponent("candidate.m4a")
            let decoded = stage.appendingPathComponent("alac-check.wav")
            do {
                try encodeALAC(canonical, wave: canonicalWave, destination: alac, control: control)
                try decodeALAC(alac, format: canonicalWave.format, frames: canonicalWave.frames, destination: decoded, control: control)
                guard try hashPCM(decoded, wave: parse(decoded, limits: limits), control: control) == pcmHash else { throw Failure(message: NSLocalizedString("IrodoriL10n_ALAC_decoded_PCM_does_not_match", value: "ALAC-decoded PCM does not match.", comment: "Irodori and AI interface")) }
                try fm.removeItem(at: decoded)
                candidates.append((.alac, alac))
            } catch is CancellationError { throw CancellationError() }
            catch {
                try? fm.removeItem(at: alac); try? fm.removeItem(at: decoded)
                warnings.append("ALAC unavailable or round-trip rejected; retained lossless alternatives")
            }
        }
        let packed = stage.appendingPathComponent("candidate.lzfse")
        let unpacked = stage.appendingPathComponent("lzfse-check.wav")
        do {
            try transform(canonical, packed, operation: COMPRESSION_STREAM_ENCODE, maximumOutput: limits.maximumBytes + 4 * 1024 * 1024, control: control)
            try transform(packed, unpacked, operation: COMPRESSION_STREAM_DECODE, maximumOutput: canonicalSize, control: control)
            guard try hashFile(unpacked, control: control) == canonicalHash else { throw Failure(message: NSLocalizedString("IrodoriL10n_Lossless_decompression_output_does_not_match", value: "Lossless decompression output does not match.", comment: "Irodori and AI interface")) }
            try fm.removeItem(at: unpacked)
            candidates.append((.lzfse, packed))
        } catch is CancellationError { throw CancellationError() }
        catch {
            try? fm.removeItem(at: packed); try? fm.removeItem(at: unpacked)
            warnings.append("LZFSE unavailable or round-trip rejected; retained original canonical WAV")
        }
        let selected = try candidates.map { ($0.0, $0.1, try size($0.1)) }.min { $0.2 < $1.2 }!
        let payloadHash = try hashFile(selected.1, control: control)
        let manifest = Manifest(version: 1, originalFileSHA256: originalHash, originalBytes: originalSize.uint64Value,
                                inputFormat: wave.format, canonicalFormat: canonicalWave.format, frames: canonicalWave.frames,
                                pcmSHA256: pcmHash, canonicalFileSHA256: canonicalHash, canonicalFileBytes: canonicalSize,
                                storage: selected.0, payloadSHA256: payloadHash, payloadBytes: selected.2,
                                decision: analysis.reason, maximumAbsoluteError: analysis.maxError,
                                maximumBlockRelativeRMSError: analysis.relative, warnings: warnings,
                                quantizationPolicy: "nearest-even/no-dither/half-LSB/per-channel-4096-frame-RMS80dB/v1")
        let ready = stage.appendingPathComponent("ready", isDirectory: true)
        try fm.createDirectory(at: ready, withIntermediateDirectories: false)
        try fm.moveItem(at: selected.1, to: ready.appendingPathComponent(selected.0.filename))
        try JSONEncoder().encode(manifest).write(to: ready.appendingPathComponent("manifest.json"), options: .atomic)
        try control.report(.publish, 0, 1)
        guard !fm.fileExists(atPath: destination.path) else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_destination_already_exists", value: "The destination already exists.", comment: "Irodori and AI interface")) }
        // Same-parent rename publishes a complete package; cancellation before here publishes nothing.
        try fm.moveItem(at: ready, to: destination)
        return manifest
    }

    /// The returned WAV is the common PCM input for future audition/voice creation.
    /// Caller owns destination and removes it when finished. Existing files are never replaced.
    static func materialize(package: URL, destination: URL, limits: Limits = Limits(), control: Control = Control()) throws -> Manifest {
        let fm = FileManager.default
        try control.check()
        guard !fm.fileExists(atPath: destination.path) else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_extraction_destination_already_exists", value: "The extraction destination already exists.", comment: "Irodori and AI interface")) }
        let metadata = package.appendingPathComponent("manifest.json")
        guard try size(metadata) <= 65536 else { throw Failure(message: NSLocalizedString("IrodoriL10n_Reference_audio_metadata_is_invalid", value: "Reference audio metadata is invalid.", comment: "Irodori and AI interface")) }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: metadata))
        guard manifest.version == 1, manifest.payloadBytes <= limits.maximumBytes,
              manifest.canonicalFileBytes <= limits.maximumBytes, manifest.originalBytes <= limits.maximumBytes else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_reference_audio_format_or_size_is_unsupported", value: "The reference audio format or size is unsupported.", comment: "Irodori and AI interface")) }
        try validate(manifest.canonicalFormat, frames: manifest.frames, limits: limits)
        guard manifest.storage != .alac || (!manifest.canonicalFormat.floatingPoint && manifest.canonicalFormat.bits >= 16) else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_reference_audio_codec_and_PCM_format_do_not_match", value: "The reference audio codec and PCM format do not match.", comment: "Irodori and AI interface")) }
        let payload = package.appendingPathComponent(manifest.storage.filename)
        guard try size(payload) == manifest.payloadBytes, try hashFile(payload, control: control) == manifest.payloadSHA256 else { throw Failure(message: NSLocalizedString("IrodoriL10n_Reference_audio_is_missing_or_corrupt", value: "Reference audio is missing or corrupt.", comment: "Irodori and AI interface")) }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".reference-read-" + UUID().uuidString + ".partial")
        defer { try? fm.removeItem(at: temporary) }
        switch manifest.storage {
        case .wav: try copy(payload, temporary, limit: limits.maximumBytes, control: control)
        case .lzfse: try transform(payload, temporary, operation: COMPRESSION_STREAM_DECODE, maximumOutput: manifest.canonicalFileBytes, control: control)
        case .alac: try decodeALAC(payload, format: manifest.canonicalFormat, frames: manifest.frames, destination: temporary, control: control)
        }
        let wave = try parse(temporary, limits: limits)
        // A future shared package is not trusted solely because its own manifest
        // supplies matching hashes. Non-finite PCM must never become a reference.
        if wave.format.floatingPoint { _ = try analyze(temporary, wave: wave, control: control, checkPrecision: false) }
        guard wave.format == manifest.canonicalFormat, wave.frames == manifest.frames,
              try hashPCM(temporary, wave: wave, control: control) == manifest.pcmSHA256 else { throw Failure(message: NSLocalizedString("IrodoriL10n_Extracted_PCM_does_not_match_the_saved_audio", value: "Extracted PCM does not match the saved audio.", comment: "Irodori and AI interface")) }
        if manifest.storage != .alac {
            guard try size(temporary) == manifest.canonicalFileBytes, try hashFile(temporary, control: control) == manifest.canonicalFileSHA256 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_extracted_original_format_does_not_match_the_saved_audio", value: "The extracted original format does not match the saved audio.", comment: "Irodori and AI interface")) }
        }
        try control.report(.materialize, 1, 1)
        try fm.moveItem(at: temporary, to: destination)
        return manifest
    }

    private static func size(_ url: URL) throws -> UInt64 {
        guard let value = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else { throw Failure(message: NSLocalizedString("IrodoriL10n_Could_not_read_the_audio_file", value: "Could not read the audio file.", comment: "Irodori and AI interface")) }
        return value.uint64Value
    }
    private static func create(_ url: URL) throws -> FileHandle {
        guard !FileManager.default.fileExists(atPath: url.path), FileManager.default.createFile(atPath: url.path, contents: nil) else { throw Failure(message: NSLocalizedString("IrodoriL10n_Could_not_create_temporary_audio", value: "Could not create temporary audio.", comment: "Irodori and AI interface")) }
        return try FileHandle(forWritingTo: url)
    }
    private static func copy(_ source: URL, _ destination: URL, limit: UInt64, control: Control) throws {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let output = try create(destination); defer { try? output.close() }
        var count: UInt64 = 0
        while true {
            let more = try autoreleasepool { () throws -> Bool in
                guard let data = try input.read(upToCount: 65536), !data.isEmpty else { return false }
                count += UInt64(data.count)
                guard count <= limit else { throw Failure(message: NSLocalizedString("IrodoriL10n_Audio_exceeds_the_size_limit", value: "Audio exceeds the size limit.", comment: "Irodori and AI interface")) }
                try control.check()
                try output.write(contentsOf: data)
                try control.report(.copy, count, limit)
                return true
            }
            if !more { break }
        }
    }
    private static func hashFile(_ url: URL, control: Control) throws -> String {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        var hash = SHA256()
        while true {
            let more = try autoreleasepool { () throws -> Bool in
                guard let data = try input.read(upToCount: 65536), !data.isEmpty else { return false }
                try control.check(); hash.update(data: data); return true
            }
            if !more { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func hashPCM(_ url: URL, wave: Wave, control: Control) throws -> String {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        try input.seek(toOffset: wave.offset)
        var left = wave.count; var hash = SHA256()
        while left > 0 {
            try autoreleasepool {
                try control.report(.verify, wave.count - left, wave.count)
                let data = try exact(input, count: Int(min(left, 65536)))
                hash.update(data: data); left -= UInt64(data.count)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func exact(_ file: FileHandle, count: Int) throws -> Data {
        var result = Data(capacity: count)
        while result.count < count {
            guard let data = try file.read(upToCount: count - result.count), !data.isEmpty else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_audio_file_is_truncated", value: "The audio file is truncated.", comment: "Irodori and AI interface")) }
            result.append(data)
        }
        return result
    }
    private static func integer(_ data: Data, _ offset: Int, _ bytes: Int) -> UInt64 {
        (0..<bytes).reduce(UInt64(0)) { $0 | (UInt64(data[offset + $1]) << (8 * $1)) }
    }
    private static func validate(_ format: Format, frames: UInt64, limits: Limits) throws {
        guard format.channels > 0, format.channels <= limits.maximumChannels,
              format.sampleRate > 0, format.sampleRate <= limits.maximumSampleRate,
              (format.floatingPoint ? [32, 64] : [8, 16, 24, 32]).contains(Int(format.bits)),
              frames > 0, Double(frames) / Double(format.sampleRate) <= limits.maximumSeconds,
              frames <= limits.maximumBytes / UInt64(format.alignment) else { throw Failure(message: NSLocalizedString("IrodoriL10n_Unsupported_PCM_format_length_or_channel_count", value: "Unsupported PCM format, length, or channel count.", comment: "Irodori and AI interface")) }
    }
    private static func parse(_ url: URL, limits: Limits) throws -> Wave {
        let length = try size(url)
        guard length <= limits.maximumBytes, length >= 44 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_size_is_invalid", value: "The WAV size is invalid.", comment: "Irodori and AI interface")) }
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        let header = try exact(input, count: 12)
        guard header.prefix(4) == Data("RIFF".utf8), header.suffix(4) == Data("WAVE".utf8) else { throw Failure(message: NSLocalizedString("IrodoriL10n_This_import_process_supports_PCM_RIFF_WAVE", value: "This import process supports PCM RIFF/WAVE.", comment: "Irodori and AI interface")) }
        let end = integer(header, 4, 4) + 8
        guard end <= length, end >= 12 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_length_information_is_invalid", value: "The WAV length information is invalid.", comment: "Irodori and AI interface")) }
        var cursor: UInt64 = 12; var format: Format?; var alignment: UInt64?; var payload: (UInt64, UInt64)?; var chunks = 0
        while cursor + 8 <= end {
            chunks += 1; guard chunks <= 4096 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_chunk_count_exceeds_the_limit", value: "The WAV chunk count exceeds the limit.", comment: "Irodori and AI interface")) }
            try input.seek(toOffset: cursor)
            let chunk = try exact(input, count: 8); let count = integer(chunk, 4, 4); let start = cursor + 8
            guard count <= end - start else { throw Failure(message: NSLocalizedString("IrodoriL10n_A_WAV_chunk_is_truncated", value: "A WAV chunk is truncated.", comment: "Irodori and AI interface")) }
            if chunk.prefix(4) == Data("fmt ".utf8) {
                guard format == nil, count >= 16 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_format_information_is_invalid", value: "The WAV format information is invalid.", comment: "Irodori and AI interface")) }
                let data = try exact(input, count: Int(min(count, 40)))
                var tag = integer(data, 0, 2)
                let bits = UInt16(integer(data, 14, 2))
                if tag == 65534 {
                    guard data.count >= 40, integer(data, 18, 2) == UInt64(bits),
                          Array(data[26..<40]) == [0,0,0,0,16,0,128,0,0,170,0,56,155,113] else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_extended_PCM_format_is_unsupported", value: "The WAV extended PCM format is unsupported.", comment: "Irodori and AI interface")) }
                    tag = integer(data, 24, 2)
                }
                guard tag == 1 || tag == 3 else { throw Failure(message: NSLocalizedString("IrodoriL10n_This_import_process_does_not_support_compressed_WAV", value: "This import process does not support compressed WAV.", comment: "Irodori and AI interface")) }
                format = Format(sampleRate: UInt32(integer(data, 4, 4)), channels: UInt16(integer(data, 2, 2)), bits: bits, floatingPoint: tag == 3)
                alignment = integer(data, 12, 2)
            } else if chunk.prefix(4) == Data("data".utf8) {
                guard payload == nil else { throw Failure(message: NSLocalizedString("IrodoriL10n_WAV_files_with_multiple_data_chunks_are_unsupported", value: "WAV files with multiple data chunks are unsupported.", comment: "Irodori and AI interface")) }
                payload = (start, count)
            }
            cursor = start + count + (count & 1)
            guard cursor <= end else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_padding_is_invalid", value: "The WAV padding is invalid.", comment: "Irodori and AI interface")) }
        }
        guard cursor == end else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_audio_chunk_boundary_is_invalid", value: "The audio chunk boundary is invalid.", comment: "Irodori and AI interface")) }
        guard let format, let payload, format.alignment > 0, alignment == UInt64(format.alignment), payload.1 % UInt64(format.alignment) == 0 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_WAV_PCM_layout_is_invalid", value: "The WAV PCM layout is invalid.", comment: "Irodori and AI interface")) }
        let result = Wave(format: format, offset: payload.0, count: payload.1)
        try validate(format, frames: result.frames, limits: limits)
        return result
    }
    private static func blocks(_ url: URL, wave: Wave, phase: Phase, control: Control, body: (Data) throws -> Void) throws {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        try input.seek(toOffset: wave.offset); var left = wave.count
        while left > 0 {
            try autoreleasepool {
                try control.report(phase, wave.count - left, wave.count)
                let data = try exact(input, count: Int(min(left, UInt64(blockFrames * wave.format.alignment))))
                try body(data); left -= UInt64(data.count)
            }
        }
    }
    private static func analyze(_ url: URL, wave: Wave, control: Control, checkPrecision: Bool = true) throws -> Analysis {
        var result = Analysis()
        guard wave.format.floatingPoint else { return result }
        result.reason = wave.format.bits == 32 ? "float32_to_int24" : "float64_preserved"
        if wave.format.bits != 32 { result.eligible = false }
        let channels = Int(wave.format.channels), bytes = Int(wave.format.bits / 8)
        try blocks(url, wave: wave, phase: .analyze, control: control) { data in
            var signal = [Double](repeating: 0, count: channels), error = signal
            for index in stride(from: 0, to: data.count, by: bytes) {
                let value = wave.format.bits == 32 ? Double(Float(bitPattern: UInt32(integer(data, index, 4)))) : Double(bitPattern: integer(data, index, 8))
                guard value.isFinite else { throw Failure(message: NSLocalizedString("IrodoriL10n_Reference_audio_contains_NaN_or_infinity_Export_valid_audio_and_impo", value: "Reference audio contains NaN or infinity. Export valid audio and import it again.", comment: "Irodori and AI interface")) }
                guard wave.format.bits == 32 && checkPrecision else { continue }
                guard value >= -1, value <= 1 - 1.0 / 8388608 else { result.eligible = false; result.reason = "float_range_preserved"; continue }
                let rounded = (value * 8388608).rounded(.toNearestOrEven) / 8388608
                let delta = abs(rounded - value)
                result.maxError = max(result.maxError, delta)
                let channel = (index / bytes) % channels
                signal[channel] += value * value; error[channel] += delta * delta
            }
            for channel in 0..<channels where signal[channel] > 0 {
                result.relative = max(result.relative, sqrt(error[channel] / signal[channel]))
            }
        }
        if result.reason != "float_range_preserved", wave.format.bits == 32,
           result.maxError > halfInt24LSB || result.relative > maximumRelativeRMSError {
            result.eligible = false; result.reason = "float_precision_preserved"
        }
        return result
    }
    private static func header(format: Format, frames: UInt64) throws -> Data {
        let count = frames * UInt64(format.alignment)
        guard count <= UInt64(UInt32.max) - 36 else { throw Failure(message: NSLocalizedString("IrodoriL10n_WAV_output_exceeds_the_limit", value: "WAV output exceeds the limit.", comment: "Irodori and AI interface")) }
        var result = Data()
        func append(_ value: UInt64, _ bytes: Int) { for index in 0..<bytes { result.append(UInt8(truncatingIfNeeded: value >> (index * 8))) } }
        result.append(Data("RIFF".utf8)); append(count + 36 + (count & 1), 4); result.append(Data("WAVEfmt ".utf8)); append(16,4)
        append(format.floatingPoint ? 3 : 1,2); append(UInt64(format.channels),2); append(UInt64(format.sampleRate),4)
        append(UInt64(format.sampleRate) * UInt64(format.alignment),4); append(UInt64(format.alignment),2); append(UInt64(format.bits),2)
        result.append(Data("data".utf8)); append(count,4)
        return result
    }
    private static func quantize(_ source: URL, wave: Wave, destination: URL, control: Control) throws {
        let format = Format(sampleRate: wave.format.sampleRate, channels: wave.format.channels, bits: 24, floatingPoint: false)
        let output = try create(destination); defer { try? output.close() }
        try output.write(contentsOf: header(format: format, frames: wave.frames))
        try blocks(source, wave: wave, phase: .quantize, control: control) { data in
            var converted = Data(capacity: data.count / 4 * 3)
            for index in stride(from: 0, to: data.count, by: 4) {
                let value = Double(Float(bitPattern: UInt32(integer(data, index, 4))))
                let rounded = (value * 8388608).rounded(.toNearestOrEven)
                guard value.isFinite, value >= -1, value <= 1 - 1.0 / 8388608, rounded >= -8388608, rounded <= 8388607,
                      abs(rounded / 8388608 - value) <= halfInt24LSB else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_conditions_for_safe_conversion_to_Int24_are_not_met", value: "The conditions for safe conversion to Int24 are not met.", comment: "Irodori and AI interface")) }
                let integer = Int32(rounded)
                for byte in 0..<3 { converted.append(UInt8(truncatingIfNeeded: integer >> (byte * 8))) }
            }
            try output.write(contentsOf: converted)
        }
        if (wave.frames * UInt64(format.alignment)) & 1 == 1 { try output.write(contentsOf: Data([0])) }
    }

    private static func pcmDescription(_ format: Format) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: Double(format.sampleRate), mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: (format.bits == 8 ? 0 : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked,
                                    mBytesPerPacket: UInt32(format.alignment), mFramesPerPacket: 1, mBytesPerFrame: UInt32(format.alignment),
                                    mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: UInt32(format.bits), mReserved: 0)
    }
    private static func checked(_ status: OSStatus) throws {
        guard status == noErr else { throw Failure(message: String(format: NSLocalizedString("IrodoriL10n_Audio_codec_processing_failed", value: "Audio codec processing failed (%@).", comment: "Irodori and AI interface"), String(describing: status))) }
    }
    private static func encodeALAC(_ source: URL, wave: Wave, destination: URL, control: Control) throws {
        var flags: UInt32 = 0
        switch wave.format.bits {
        case 16: flags = kAppleLosslessFormatFlag_16BitSourceData
        case 24: flags = kAppleLosslessFormatFlag_24BitSourceData
        case 32: flags = kAppleLosslessFormatFlag_32BitSourceData
        default: throw Failure(message: NSLocalizedString("IrodoriL10n_Unsupported_ALAC_PCM_precision", value: "Unsupported ALAC PCM precision.", comment: "Irodori and AI interface"))
        }
        var description = AudioStreamBasicDescription(mSampleRate: Double(wave.format.sampleRate), mFormatID: kAudioFormatAppleLossless,
                                                      mFormatFlags: flags, mBytesPerPacket: 0, mFramesPerPacket: 4096, mBytesPerFrame: 0,
                                                      mChannelsPerFrame: UInt32(wave.format.channels), mBitsPerChannel: 0, mReserved: 0)
        var file: ExtAudioFileRef?
        try checked(ExtAudioFileCreateWithURL(destination as CFURL, kAudioFileM4AType, &description, nil, AudioFileFlags.eraseFile.rawValue, &file))
        guard let file else { throw Failure(message: NSLocalizedString("IrodoriL10n_Could_not_create_the_ALAC_file", value: "Could not create the ALAC file.", comment: "Irodori and AI interface")) }
        var closed = false; defer { if !closed { ExtAudioFileDispose(file) } }
        var pcm = pcmDescription(wave.format)
        try checked(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: pcm)), &pcm))
        try blocks(source, wave: wave, phase: .compress, control: control) { data in
            try data.withUnsafeBytes { bytes in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(wave.format.channels), mDataByteSize: UInt32(data.count), mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
                try checked(ExtAudioFileWrite(file, UInt32(data.count / wave.format.alignment), &buffers))
            }
        }
        try checked(ExtAudioFileDispose(file)); closed = true
    }
    private static func decodeALAC(_ source: URL, format: Format, frames: UInt64, destination: URL, control: Control) throws {
        var file: ExtAudioFileRef?
        try checked(ExtAudioFileOpenURL(source as CFURL, &file))
        guard let file else { throw Failure(message: NSLocalizedString("IrodoriL10n_Could_not_read_ALAC", value: "Could not read ALAC.", comment: "Irodori and AI interface")) }
        defer { ExtAudioFileDispose(file) }
        var actual = AudioStreamBasicDescription(); var length = UInt32(MemoryLayout.size(ofValue: actual))
        try checked(ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileDataFormat, &length, &actual))
        guard actual.mFormatID == kAudioFormatAppleLossless, actual.mSampleRate == Double(format.sampleRate), actual.mChannelsPerFrame == UInt32(format.channels) else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_codec_changed_the_sample_rate_or_channel_count", value: "The codec changed the sample rate or channel count.", comment: "Irodori and AI interface")) }
        var pcm = pcmDescription(format)
        try checked(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout.size(ofValue: pcm)), &pcm))
        let output = try create(destination); defer { try? output.close() }
        try output.write(contentsOf: header(format: format, frames: frames))
        var data = Data(count: blockFrames * format.alignment); var total: UInt64 = 0
        while true {
            let more = try autoreleasepool { () throws -> Bool in
                try control.report(.verify, total, frames)
                var count = UInt32(blockFrames)
                try data.withUnsafeMutableBytes { bytes in
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(format.channels), mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                    try checked(ExtAudioFileRead(file, &count, &buffers))
                }
                if count == 0 { return false }
                total += UInt64(count)
                guard total <= frames else { throw Failure(message: NSLocalizedString("IrodoriL10n_Decoded_audio_exceeds_the_expected_length", value: "Decoded audio exceeds the expected length.", comment: "Irodori and AI interface")) }
                try output.write(contentsOf: data.prefix(Int(count) * format.alignment))
                return true
            }
            if !more { break }
        }
        guard total == frames else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_decoded_audio_length_does_not_match", value: "The decoded audio length does not match.", comment: "Irodori and AI interface")) }
        if (frames * UInt64(format.alignment)) & 1 == 1 { try output.write(contentsOf: Data([0])) }
    }
    private static func transform(_ source: URL, _ destination: URL, operation: compression_stream_operation, maximumOutput: UInt64, control: Control) throws {
        let input = try FileHandle(forReadingFrom: source); defer { try? input.close() }
        let output = try create(destination); defer { try? output.close() }
        let capacity = 65536
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        var stream = compression_stream(dst_ptr: buffer, dst_size: 0, src_ptr: UnsafePointer(buffer), src_size: 0, state: nil)
        guard compression_stream_init(&stream, operation, COMPRESSION_LZFSE) != COMPRESSION_STATUS_ERROR else { throw Failure(message: NSLocalizedString("IrodoriL10n_Could_not_start_lossless_compression", value: "Could not start lossless compression.", comment: "Irodori and AI interface")) }
        defer { compression_stream_destroy(&stream) }
        var ended = false; var total: UInt64 = 0
        while !ended {
            try autoreleasepool {
            try control.report(.compress, total, maximumOutput)
            let data = try input.read(upToCount: capacity) ?? Data()
            try data.withUnsafeBytes { bytes in
                stream.src_ptr = bytes.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(buffer)
                stream.src_size = bytes.count
                repeat {
                    try control.check()
                    stream.dst_ptr = buffer; stream.dst_size = capacity
                    let before = stream.src_size
                    let status = compression_stream_process(&stream, data.isEmpty ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    let produced = capacity - stream.dst_size; total += UInt64(produced)
                    guard total <= maximumOutput, status != COMPRESSION_STATUS_ERROR else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_lossless_compression_format_or_decompressed_size_is_invalid", value: "The lossless compression format or decompressed size is invalid.", comment: "Irodori and AI interface")) }
                    if produced > 0 { try output.write(contentsOf: Data(bytes: buffer, count: produced)) }
                    if status == COMPRESSION_STATUS_END {
                        guard stream.src_size == 0 else { throw Failure(message: NSLocalizedString("IrodoriL10n_The_end_of_the_compressed_data_is_invalid", value: "The end of the compressed data is invalid.", comment: "Irodori and AI interface")) }
                        ended = true; break
                    }
                    if produced == 0 && stream.src_size == before { throw Failure(message: NSLocalizedString("IrodoriL10n_Compressed_data_is_truncated_or_processing_cannot_proceed", value: "Compressed data is truncated or processing cannot proceed.", comment: "Irodori and AI interface")) }
                } while stream.src_size > 0 || stream.dst_size == 0 || data.isEmpty
            }
            }
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw Failure(message: NSLocalizedString("IrodoriL10n_Compressed_data_has_extra_trailing_content", value: "Compressed data has extra trailing content.", comment: "Irodori and AI interface")) }
    }
}
