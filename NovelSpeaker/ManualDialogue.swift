import Foundation
import CryptoKit
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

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

    private init(content: String, revision: UUID, intervals: [Interval]) {
        self.content = content
        self.revision = revision
        self.intervals = intervals
    }

    func effectiveForStorefront(allowsOptionalFeatures: Bool) -> Self {
        guard !allowsOptionalFeatures else { return self }
        return Self(content: content, revision: revision, intervals: intervals.map {
            Interval(range: $0.range, speaker: $0.speaker.effectiveForStorefront(allowsOptionalFeatures: false))
        })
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
    static func candidates(_ content: String, rule: DialogueDetectionRule = .japanese) -> [ManualDialogueCandidate] {
        var result:[ManualDialogueCandidate]=[]
        scan(content,rule:rule) {range, first, end in
            let before = content.index(first, offsetBy: -30, limitedBy: content.startIndex) ?? content.startIndex
            let after = content.index(end, offsetBy: 30, limitedBy: content.endIndex) ?? content.endIndex
            result.append(ManualDialogueCandidate(range:range,
                text:String(content[first..<end]),context:String(content[before..<first]) + NSLocalizedString("ManualDialogue_ContextMarker",value:"[Dialogue]",comment:"Marker replacing dialogue in the surrounding context preview") + String(content[end..<after])))
        }
        return result
    }

    static func boundedRanges(_ content:String,rule:DialogueDetectionRule,limit:Int)->[NSRange]? {
        enum Overflow:Error {case limit}
        var result:[NSRange]=[]
        do {
            try scan(content,rule:rule) {range, _, _ in
                guard result.count<limit else {throw Overflow.limit}
                result.append(range)
            }
            return result
        } catch {return nil}
    }

    private static func scan(_ content:String,rule:DialogueDetectionRule,
                             yield:(NSRange,String.Index,String.Index)throws->Void) rethrows {
        let pairs = rule.pairs
        var stack:[Character]=[]
        var start:String.Index?
        var offset=0,startOffset=0,backslashes=0
        for index in content.indices {
            let c=content[index]
            let width=String(c).utf16.count
            let escaped=c == "\"" && backslashes % 2 == 1
            backslashes=c == "\\" ? backslashes+1 : 0
            defer {offset+=width}
            if escaped {continue}
            if let end=pairs[c],c != stack.last {
                if stack.isEmpty {start=index;startOffset=offset}
                stack.append(end)
            } else if c == stack.last {
                stack.removeLast()
                if stack.isEmpty,let first=start {
                    let end=content.index(after:index)
                    try yield(NSRange(location:startOffset,length:offset+width-startOffset),first,end)
                    start=nil
                }
            }
        }
    }
}

/// Persisted per novel, independently of the app's display language.
enum DialogueDetectionRule: String, CaseIterable {
    case japanese, doubleQuotes, combined
    var title: String {
        switch self {
        case .japanese: return NSLocalizedString("DialogueRule_Japanese", value: "Corner brackets: 「…」 / 『…』", comment: "")
        case .doubleQuotes: return NSLocalizedString("DialogueRule_Double", value: "Double quotes: \"…\" / “…”", comment: "")
        case .combined: return NSLocalizedString("DialogueRule_Combined", value: "Corner brackets and double quotes", comment: "")
        }
    }
    var pairs: [Character: Character] {
        switch self {
        case .japanese: return ["「":"」", "『":"』"]
        case .doubleQuotes: return ["\"":"\"", "“":"”"]
        case .combined: return ["「":"」", "『":"』", "\"":"\"", "“":"”"]
        }
    }
}

/// No network, audio selection, or app-locale input. Inject recognition for stable tests.
enum DialogueRuleInference {
    struct LanguageScore { let language: String; let confidence: Double }
    static let pending = "choose"
    static func initialRule(sample: String, recognize: (String) -> [LanguageScore] = recognize) -> DialogueDetectionRule? {
        let bounded = String(sample.prefix(6000))
        guard bounded.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 120 else { return nil }
        let scores = recognize(bounded).sorted { $0.confidence > $1.confidence }
        guard let best = scores.first, best.confidence >= 0.9,
              best.confidence - (scores.dropFirst().first?.confidence ?? 0) >= 0.25 else { return nil }
        switch best.language {
        case "ja": return .japanese
        case "en", "ko": return .doubleQuotes
        default: return nil // Chinese and other languages can use several conventions.
        }
    }
    static func recognize(_ text: String) -> [LanguageScore] {
        #if canImport(NaturalLanguage)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.languageHypotheses(withMaximum: 3).map { LanguageScore(language: $0.key.rawValue, confidence: $0.value) }
        #else
        return []
        #endif
    }
}
