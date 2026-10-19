import Foundation
import CryptoKit

/// UTF-16 ranges always refer to the exact, unmodified page (never speech/ruby-expanded text).
struct ManualDialogueSpan {
    let range: NSRange
    let speaker: SpeakerSetting
}

struct ManualDialogueSnapshot {
    struct Interval {
        let range: Range<String.Index>
        let speaker: SpeakerSetting
    }
    let content: String
    let revision: UUID
    let intervals: [Interval]

    static func boundaryIndex(for content: String) -> [Int:String.Index] {
        var positions: [Int:String.Index] = [:]
        positions.reserveCapacity(min(content.utf8.count, 32_768))
        var offset = 0
        for index in content.indices {
            positions[offset] = index
            let next = content.index(after: index)
            offset += content[index..<next].utf16.count
        }
        positions[offset] = content.endIndex
        return positions
    }

    init(content: String, revision: UUID = UUID(), spans: [ManualDialogueSpan], boundaryIndex: [Int:String.Index]? = nil) {
        self.content = content
        self.revision = revision
        // Build once, outside classification. Ignore malformed/overlapping imported ranges.
        var result: [Interval] = []
        let positions = boundaryIndex ?? Self.boundaryIndex(for: content)
        for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
            guard span.range.location >= 0, span.range.length > 0, span.range.location <= Int.max - span.range.length,
                  let lower = positions[span.range.location], let upper = positions[span.range.location + span.range.length],
                  result.last.map({ $0.range.upperBound <= lower }) ?? true else { continue }
            result.append(Interval(range: lower..<upper, speaker: span.speaker))
        }
        intervals = result
    }

    func speaker(at index: String.Index) -> SpeakerSetting? {
        var low = 0, high = intervals.count
        while low < high {
            let mid = (low + high) / 2
            if intervals[mid].range.upperBound <= index { low = mid + 1 } else { high = mid }
        }
        guard low < intervals.count, intervals[low].range.contains(index) else { return nil }
        return intervals[low].speaker
    }

    /// Classifier chunks retain page indices, so no prefix scans / offset recomputation are needed.
    func blocks(in range: Range<String.Index>, indexedMods: [Character:[SpeechModSetting]],
                fallback: SpeakerSetting, wait: SpeechWaitConfig?) -> [SpeechBlockInfo] {
        var low = 0, high = intervals.count
        while low < high {
            let mid = (low + high) / 2
            if intervals[mid].range.upperBound <= range.lowerBound { low = mid + 1 } else { high = mid }
        }
        var cursor = range.lowerBound
        var result: [SpeechBlockInfo] = []
        func append(_ end: String.Index, _ speaker: SpeakerSetting) {
            guard cursor < end else { return }
            result += StoryTextClassifier.generateBlockFromSpeechMod(text: String(content[cursor..<end]),
                indexedSpeechModArray: indexedMods, speakerSetting: speaker,
                waitConfig: end == range.upperBound ? wait : nil)
            cursor = end
        }
        var i = low
        while i < intervals.count, intervals[i].range.lowerBound < range.upperBound {
            let interval = intervals[i]
            append(max(cursor, interval.range.lowerBound), fallback)
            append(min(range.upperBound, interval.range.upperBound), interval.speaker)
            i += 1
        }
        append(range.upperBound, fallback)
        return result
    }
}

struct ManualDialogueCandidate {
    let range: NSRange
    let text: String
    let context: String
}

enum ManualDialogueDetector {
    static func hash(_ content: String) -> String {
        SHA256.hash(data: Data(content.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Only complete outer dialogue ranges become editable rows. Nested quotes stay in the row.
    static func candidates(_ content: String) -> [ManualDialogueCandidate] {
        let pairs: [Character:Character] = ["「":"」", "『":"』"]
        var stack: [Character] = []
        var start: String.Index?
        var offset = 0
        var startOffset = 0
        var result: [ManualDialogueCandidate] = []
        for index in content.indices {
            let c = content[index]
            let width = String(c).utf16.count
            defer { offset += width }
            if let end = pairs[c] {
                if stack.isEmpty { start = index; startOffset = offset }
                stack.append(end)
            } else if c == stack.last {
                stack.removeLast()
                if stack.isEmpty, let first = start {
                    let end = content.index(after: index)
                    let before = content.index(first, offsetBy: -30, limitedBy: content.startIndex) ?? content.startIndex
                    let after = content.index(end, offsetBy: 30, limitedBy: content.endIndex) ?? content.endIndex
                    result.append(ManualDialogueCandidate(range: NSRange(location: startOffset, length: offset + width - startOffset),
                        text: String(content[first..<end]), context: String(content[before..<first]) + "【セリフ】" + String(content[end..<after])))
                    start = nil
                }
            }
        }
        return result
    }
}
