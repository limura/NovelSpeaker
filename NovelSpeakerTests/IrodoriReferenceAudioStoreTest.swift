import XCTest
import CryptoKit
@testable import NovelSpeaker

final class IrodoriReferenceAudioStoreTest: XCTestCase {
    private typealias Store = IrodoriReferenceAudioStore
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reference-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func wave(_ pcm: Data, bits: Int, float: Bool, channels: Int = 1, rate: Int = 48000) -> Data {
        var data = Data()
        func add(_ value: UInt64, _ bytes: Int) { for i in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
        data.append(Data("RIFF".utf8)); add(UInt64(36 + pcm.count + pcm.count % 2),4)
        data.append(Data("WAVEfmt ".utf8)); add(16,4); add(float ? 3 : 1,2); add(UInt64(channels),2)
        add(UInt64(rate),4); add(UInt64(rate * channels * bits / 8),4); add(UInt64(channels * bits / 8),2); add(UInt64(bits),2)
        data.append(Data("data".utf8)); add(UInt64(pcm.count),4); data.append(pcm)
        if pcm.count % 2 == 1 { data.append(0) }
        return data
    }
    private func floats(_ samples: [Float], channels: Int = 1, rate: Int = 48000) -> Data {
        var pcm = Data()
        for value in samples { let bits = value.bitPattern; for i in 0..<4 { pcm.append(UInt8(truncatingIfNeeded: bits >> (8 * i))) } }
        return wave(pcm, bits: 32, float: true, channels: channels, rate: rate)
    }
    private func integers(_ samples: [Int32], bits: Int, channels: Int = 1, rate: Int = 48000) -> Data {
        var pcm = Data()
        for value in samples { for i in 0..<(bits / 8) { pcm.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
        return wave(pcm, bits: bits, float: false, channels: channels, rate: rate)
    }
    private func imported(_ data: Data, root: URL) throws -> (Store.Manifest, URL, URL) {
        let source = root.appendingPathComponent(UUID().uuidString + ".wav")
        let package = root.appendingPathComponent(UUID().uuidString)
        let decoded = root.appendingPathComponent(UUID().uuidString + "-decoded.wav")
        try data.write(to: source)
        let manifest = try Store.importAudio(source: source, destination: package)
        let read = try Store.materialize(package: package, destination: decoded)
        XCTAssertEqual(read.pcmSHA256, manifest.pcmSHA256)
        XCTAssertEqual(try Data(contentsOf: source), data)
        XCTAssertLessThanOrEqual(manifest.payloadBytes, manifest.canonicalFileBytes)
        return (manifest, package, decoded)
    }
    private func assertClean(_ root: URL) throws {
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".reference-") })
    }
    func testFloat32BoundariesHalfLSBRoundingAndOddMonoFrames() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let values: [Float] = [-1, -1 + Float(Store.halfInt24LSB), 0, 0.5, 1 - 1.0 / 8388608]
        let (manifest, _, decoded) = try imported(floats(values), root: root)
        XCTAssertEqual(manifest.decision, "float32_to_int24")
        XCTAssertEqual(manifest.canonicalFormat.bits, 24); XCTAssertEqual(manifest.frames, 5)
        XCTAssertLessThanOrEqual(manifest.maximumAbsoluteError, Store.halfInt24LSB)
        let pcm = try Data(contentsOf: decoded).dropFirst(44).prefix(15)
        XCTAssertEqual(Array(pcm.prefix(3)), [0,0,128])
        try assertClean(root)
    }
    func testRangeExcessAndPositiveOnePreserveOriginalFormatExactly() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for value: Float in [1, Float(bitPattern: 0x3f7fffff), 1.1, -1.1, Float.greatestFiniteMagnitude] {
            let data = floats([0, value, 0])
            let (manifest, _, decoded) = try imported(data, root: root)
            XCTAssertEqual(manifest.decision, "float_range_preserved")
            XCTAssertEqual(manifest.canonicalFormat.bits, 32); XCTAssertTrue(manifest.canonicalFormat.floatingPoint)
            XCTAssertEqual(try Data(contentsOf: decoded), data)
        }
    }
    func testTinyRelativeErrorPreservesButExactlyRepresentableTinyCanConvert() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let data = floats([1e-12, -1e-12, Float.leastNonzeroMagnitude])
        let (tiny, _, decoded) = try imported(data, root: root)
        XCTAssertEqual(tiny.decision, "float_precision_preserved")
        XCTAssertGreaterThan(tiny.maximumBlockRelativeRMSError, Store.maximumRelativeRMSError)
        XCTAssertEqual(try Data(contentsOf: decoded), data)
        let (exact, _, _) = try imported(floats([1.0 / 8388608, -1.0 / 8388608]), root: root)
        XCTAssertEqual(exact.decision, "float32_to_int24"); XCTAssertEqual(exact.maximumAbsoluteError, 0)
    }
    func testQuietStereoChannelAndQuietBlockCannotHideBehindLoudAudio() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let stereo = (0..<5000).flatMap { _ in [Float(0.5), Float(1e-12)] }
        let (channel, _, _) = try imported(floats(stereo, channels: 2), root: root)
        XCTAssertEqual(channel.decision, "float_precision_preserved"); XCTAssertEqual(channel.canonicalFormat.channels, 2)
        let (block, _, _) = try imported(floats(Array(repeating: Float(0.5), count: 4096) + Array(repeating: Float(1e-12), count: 4096)), root: root)
        XCTAssertEqual(block.decision, "float_precision_preserved")
    }
    func testSilenceHasNoDitherAndLosslessRoundTrip() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, _, decoded) = try imported(floats(Array(repeating: 0, count: 8192)), root: root)
        XCTAssertEqual(manifest.decision, "float32_to_int24")
        XCTAssertEqual(manifest.maximumAbsoluteError, 0); XCTAssertEqual(manifest.maximumBlockRelativeRMSError, 0)
        XCTAssertTrue(try Data(contentsOf: decoded).dropFirst(44).allSatisfy { $0 == 0 })
        XCTAssertLessThan(manifest.payloadBytes, 1000)
    }
    func testNaNAndInfAreErrorsEvenFollowingAnOutOfRangeSample() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for value: Float in [.nan, .infinity, -.infinity] {
            let source = root.appendingPathComponent(UUID().uuidString + ".wav"); let dest = root.appendingPathComponent(UUID().uuidString)
            let data = floats([2, value]); try data.write(to: source)
            XCTAssertThrowsError(try Store.importAudio(source: source, destination: dest))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path)); XCTAssertEqual(try Data(contentsOf: source), data)
            try assertClean(root)
        }
    }
    func testFloat64PreservedAndNonfiniteRejected() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for value in [0.125, Double.infinity] {
            var pcm = Data(); for i in 0..<8 { pcm.append(UInt8(truncatingIfNeeded: value.bitPattern >> (i * 8))) }
            let data = wave(pcm, bits: 64, float: true)
            if value.isFinite {
                let (m, _, output) = try imported(data, root: root)
                XCTAssertEqual(m.decision, "float64_preserved"); XCTAssertEqual(try Data(contentsOf: output), data)
            } else {
                let input = root.appendingPathComponent("invalid64.wav"); try data.write(to: input)
                XCTAssertThrowsError(try Store.importAudio(source: input, destination: root.appendingPathComponent("invalid64")))
            }
        }
    }
    func testInteger16And24And32NeverInflateAndALACIsExact() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for bits in [16, 24, 32] {
            let maximum: Int32 = bits == 32 ? Int32.max : (1 << (bits - 1)) - 1
            let minimum: Int32 = bits == 32 ? Int32.min : -(1 << (bits - 1))
            let samples = (0..<8192).map { i in [minimum, maximum, 0, 123, -456, 789][i % 6] }
            let data = integers(samples, bits: bits, channels: 2, rate: 44100)
            let (manifest, _, output) = try imported(data, root: root)
            XCTAssertEqual(manifest.decision, "integer_pcm_unchanged")
            XCTAssertEqual(manifest.canonicalFormat.bits, UInt16(bits)); XCTAssertEqual(manifest.canonicalFormat.channels, 2)
            XCTAssertEqual(manifest.canonicalFormat.sampleRate, 44100)
            XCTAssertEqual(try Data(contentsOf: output).dropFirst(44).prefix(samples.count * bits / 8), data.dropFirst(44).prefix(samples.count * bits / 8))
            XCTAssertFalse(manifest.warnings.contains { $0.hasPrefix("ALAC") }, "\(bits)-bit ALAC round trip must be exercised")
        }
    }
    func testShortInputNeverGetsLargerAndReadOnlySourceIsUntouched() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("readonly.wav"); let data = integers([123, -456, 789], bits: 16)
        try data.write(to: input); try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: input.path)
        let manifest = try Store.importAudio(source: input, destination: root.appendingPathComponent("package"))
        XCTAssertLessThanOrEqual(manifest.payloadBytes, UInt64(data.count))
        XCTAssertEqual(try Data(contentsOf: input), data)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: input.path)[.posixPermissions] as? NSNumber)?.intValue, 0o444)
    }
    func testInvalidInputLimitsAndExistingDestinationLeaveNoPartialFiles() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.wav"); let destination = root.appendingPathComponent("package")
        let data = floats(Array(repeating: 0.25, count: 100)); try data.write(to: input)
        var limits = Store.Limits(); limits.maximumBytes = UInt64(data.count - 1)
        XCTAssertThrowsError(try Store.importAudio(source: input, destination: destination, limits: limits))
        limits = Store.Limits(); limits.maximumSeconds = 0.001
        XCTAssertThrowsError(try Store.importAudio(source: input, destination: destination, limits: limits))
        try Data([1,2,3]).write(to: input)
        XCTAssertThrowsError(try Store.importAudio(source: input, destination: destination))
        try data.write(to: input); try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let marker = destination.appendingPathComponent("keep"); try Data([7]).write(to: marker)
        XCTAssertThrowsError(try Store.importAudio(source: input, destination: destination))
        XCTAssertEqual(try Data(contentsOf: marker), Data([7])); try assertClean(root)
    }
    func testCancellationAtEachWritePhaseIsAtomic() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.wav")
        try floats((0..<40000).map { Float(sin(Double($0) * 0.1) * 0.5) }).write(to: input)
        for phase: Store.Phase in [.copy, .analyze, .quantize, .compress, .verify, .publish] {
            var cancel = false
            let destination = root.appendingPathComponent(UUID().uuidString)
            let control = Store.Control(isCancelled: { cancel }, progress: { seen, done, _ in if seen == phase && (done > 0 || phase == .publish) { cancel = true } })
            XCTAssertThrowsError(try Store.importAudio(source: input, destination: destination, control: control)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)); try assertClean(root)
        }
    }
    func testRealWorkerTaskCancellationRemovesIntermediateData() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.wav"); let destination = root.appendingPathComponent("package")
        try floats(Array(repeating: 0.25, count: 20000)).write(to: input)
        let entered = XCTestExpectation(description: "worker copy began"); let gate = DispatchSemaphore(value: 0)
        let task = Task.detached {
            var first = true
            let control = Store.Control(progress: { phase, _, _ in if phase == .copy && first { first = false; entered.fulfill(); gate.wait() } })
            return try Store.importAudio(source: input, destination: destination, control: control)
        }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel(); gate.signal()
        do { _ = try await task.value; XCTFail("cancelled import published") } catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)); try assertClean(root)
    }
    func testCorruptStoredPayloadAndReadCancellationCannotPublishWav() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, package, _) = try imported(floats(Array(repeating: 0, count: 8192)), root: root)
        var cancelled = false
        let output = root.appendingPathComponent("cancelled.wav")
        let control = Store.Control(isCancelled: { cancelled }, progress: { phase, _, _ in if phase == .materialize { cancelled = true } })
        XCTAssertThrowsError(try Store.materialize(package: package, destination: output, control: control)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)); try assertClean(root)
        let payload = package.appendingPathComponent(manifest.storage.filename); try Data([0,1,2]).write(to: payload)
        XCTAssertThrowsError(try Store.materialize(package: package, destination: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)); try assertClean(root)
    }
    func testPermittedExistingFloat32FixtureIfProvided() throws {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("ReferenceFloat32Fixture.wav")
        guard FileManager.default.fileExists(atPath: input.path) else { throw XCTSkip("Optional existing permitted fixture not provided") }
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try Store.importAudio(source: input, destination: root.appendingPathComponent("package"))
        _ = try Store.materialize(package: root.appendingPathComponent("package"), destination: root.appendingPathComponent("canonical.wav"))
        print("REFERENCE_IMPORT_FIXTURE decision=\(manifest.decision) originalBytes=\(manifest.originalBytes) storedBytes=\(manifest.payloadBytes) codec=\(manifest.storage.rawValue) maxAbs=\(manifest.maximumAbsoluteError) maxRelativeBlockRMS=\(manifest.maximumBlockRelativeRMSError)")
    }
}

extension IrodoriReferenceAudioStoreTest {
    func testEightBitUnsignedPCMIsPreservedWithoutInflation() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let data = wave(Data([0,127,128,255,42]), bits: 8, float: false)
        let (manifest, _, decoded) = try imported(data, root: root)
        XCTAssertEqual(manifest.canonicalFormat.bits, 8)
        XCTAssertEqual(try Data(contentsOf: decoded), data)
    }
    func testCompressedStreamCorruptionAndExpansionLimitAreRejected() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, package, _) = try imported(floats(Array(repeating: 0, count: 8192)), root: root)
        XCTAssertEqual(manifest.storage, .lzfse)
        let metadata = package.appendingPathComponent("manifest.json")
        let originalMetadata = try Data(contentsOf: metadata)
        let payload = package.appendingPathComponent(manifest.storage.filename)
        let originalPayload = try Data(contentsOf: payload)
        var forged = try XCTUnwrap(JSONSerialization.jsonObject(with: originalMetadata) as? [String: Any])
        let truncated = originalPayload.dropLast(3)
        try truncated.write(to: payload)
        forged["payloadBytes"] = truncated.count
        forged["payloadSHA256"] = SHA256.hash(data: truncated).map { String(format: "%02x", $0) }.joined()
        try JSONSerialization.data(withJSONObject: forged).write(to: metadata)
        let output = root.appendingPathComponent("invalid.wav")
        XCTAssertThrowsError(try Store.materialize(package: package, destination: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)); try assertClean(root)
        try originalPayload.write(to: payload)
        forged = try XCTUnwrap(JSONSerialization.jsonObject(with: originalMetadata) as? [String: Any])
        forged["canonicalFileBytes"] = 44
        try JSONSerialization.data(withJSONObject: forged).write(to: metadata)
        XCTAssertThrowsError(try Store.materialize(package: package, destination: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)); try assertClean(root)
    }
    func testEmptyMalformedAndTooManyChannelsAreRejected() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        var malformed = integers([1,2,3,4], bits: 16); malformed[40] = 255
        for data in [wave(Data(), bits: 16, float: false), malformed, integers(Array(repeating: 0, count: 9), bits: 16, channels: 9)] {
            let source = root.appendingPathComponent(UUID().uuidString + ".wav"); try data.write(to: source)
            XCTAssertThrowsError(try Store.importAudio(source: source, destination: root.appendingPathComponent(UUID().uuidString)))
            XCTAssertEqual(try Data(contentsOf: source), data); try assertClean(root)
        }
    }
}

extension IrodoriReferenceAudioStoreTest {
    func testForgedMatchingHashesCannotMakeNaNAValidReference() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let (manifest, package, _) = try imported(floats([2]), root: root)
        XCTAssertEqual(manifest.storage, .wav)
        let payload = package.appendingPathComponent(manifest.storage.filename)
        var data = try Data(contentsOf: payload)
        let nan = Float.nan.bitPattern
        for i in 0..<4 { data[44 + i] = UInt8(truncatingIfNeeded: nan >> (8 * i)) }
        try data.write(to: payload)
        let metadata = package.appendingPathComponent("manifest.json")
        var forged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
        let fileHash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        forged["payloadSHA256"] = fileHash; forged["canonicalFileSHA256"] = fileHash
        forged["pcmSHA256"] = SHA256.hash(data: data.dropFirst(44)).map { String(format: "%02x", $0) }.joined()
        try JSONSerialization.data(withJSONObject: forged).write(to: metadata)
        let output = root.appendingPathComponent("invalid.wav")
        XCTAssertThrowsError(try Store.materialize(package: package, destination: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path)); try assertClean(root)
    }
    func testLongInputStreamsAndMatchesIndependentPCMHash() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("long.wav")
        let count = 8 * 1024 * 1024
        var header = wave(Data(), bits: 16, float: false)
        for i in 0..<4 {
            header[4 + i] = UInt8(truncatingIfNeeded: (count + 36) >> (8 * i))
            header[40 + i] = UInt8(truncatingIfNeeded: count >> (8 * i))
        }
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: header))
        let handle = try FileHandle(forWritingTo: source); try handle.seekToEnd()
        let chunk = Data((0..<65536).map { UInt8(1 + $0 % 4) })
        var expected = SHA256()
        for _ in 0..<128 { try autoreleasepool { try handle.write(contentsOf: chunk); expected.update(data: chunk) } }
        try handle.close()
        let manifest = try Store.importAudio(source: source, destination: root.appendingPathComponent("package"))
        XCTAssertEqual(manifest.frames, UInt64(count / 2))
        XCTAssertEqual(manifest.pcmSHA256, expected.finalize().map { String(format: "%02x", $0) }.joined())
        let output = root.appendingPathComponent("decoded.wav")
        _ = try Store.materialize(package: root.appendingPathComponent("package"), destination: output)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue, count + 44)
        print("REFERENCE_IMPORT_LONG inputBytes=\(count + 44) storedBytes=\(manifest.payloadBytes) frames=\(manifest.frames) codec=\(manifest.storage.rawValue)")
        try assertClean(root)
    }
    func testExtensibleFloatWavKeepsRateAndChannelCount() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let classic = floats([0.5, -0.5], rate: 44100)
        var format = Data(classic[20..<36]); format[0] = 254; format[1] = 255
        format.append(contentsOf: [22,0,32,0,4,0,0,0,3,0,0,0,0,0,16,0,128,0,0,170,0,56,155,113])
        var data = Data("RIFF".utf8); data.append(contentsOf: [0,0,0,0]); data.append(Data("WAVEfmt ".utf8)); data.append(contentsOf: [40,0,0,0]); data.append(format)
        data.append(Data("data".utf8)); data.append(contentsOf: [8,0,0,0]); data.append(classic.dropFirst(44))
        for i in 0..<4 { data[4 + i] = UInt8(truncatingIfNeeded: (data.count - 8) >> (8 * i)) }
        let (manifest, _, _) = try imported(data, root: root)
        XCTAssertEqual(manifest.canonicalFormat.sampleRate, 44100); XCTAssertEqual(manifest.canonicalFormat.channels, 1)
        XCTAssertEqual(manifest.decision, "float32_to_int24")
    }
    func testPCMRangePreserves24BitAndFloat64SamplesAndWholeFile() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at:root) }
        for floating in [false,true] {
            let pcm: Data
            let bits: Int
            if floating { var data=Data(); for value in [Double](repeating:0.123456789123,count:48000) { var x=value.bitPattern.littleEndian; withUnsafeBytes(of:&x){data.append(contentsOf:$0)} }; pcm=data; bits=64 }
            else { var data=Data(); for _ in 0..<48000 { data.append(contentsOf:[0x13,0x27,0x01]) }; pcm=data; bits=24 }
            let source=root.appendingPathComponent("source-\(bits).wav"); let input=wave(pcm,bits:bits,float:floating)
            try input.write(to:source)
            let cut=root.appendingPathComponent("cut-\(bits).wav")
            try Store.trimWave(source:source,destination:cut,start:0.25,end:0.75)
            XCTAssertEqual(try Store.waveDuration(cut),0.5,accuracy:0.0001)
            let expected=pcm.subdata(in:(12000 * bits/8)..<(36000 * bits/8))
            XCTAssertEqual(try Data(contentsOf:cut).dropFirst(44),expected)
            let whole=root.appendingPathComponent("whole-\(bits).wav")
            try Store.trimWave(source:source,destination:whole,start:0,end:1)
            XCTAssertEqual(try Data(contentsOf:whole),input)
            let odd=root.appendingPathComponent("one-frame-\(bits).wav")
            try Store.trimWave(source:source,destination:odd,start:0,end:1.0/48000)
            XCTAssertEqual(try Store.waveDuration(odd),1.0/48000,accuracy:0.0000001)
            XCTAssertEqual(try Data(contentsOf:odd).dropFirst(44).prefix(bits/8),pcm.prefix(bits/8))
        }
    }

    func testTrimRejectsNonFiniteSelectedSamplesAndCleansDestination() throws {
        let root=try directory(); defer { try? FileManager.default.removeItem(at:root) }
        let source=root.appendingPathComponent("invalid.wav")
        var values=[Float](repeating:0.1,count:48000); values[24000] = .nan
        try floats(values).write(to:source)
        let bad=root.appendingPathComponent("bad.wav")
        XCTAssertThrowsError(try Store.trimWave(source:source,destination:bad,start:0.25,end:0.75))
        XCTAssertFalse(FileManager.default.fileExists(atPath:bad.path))
        let good=root.appendingPathComponent("good.wav")
        XCTAssertNoThrow(try Store.trimWave(source:source,destination:good,start:0,end:0.25))
        let cancelled=root.appendingPathComponent("cancelled.wav")
        XCTAssertThrowsError(try Store.trimWave(source:source,destination:cancelled,start:0,end:0.25,control:.init(isCancelled:{true})))
        XCTAssertFalse(FileManager.default.fileExists(atPath:cancelled.path))
    }

}
