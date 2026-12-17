import UIKit
import RealmSwift

struct ReaderAudioColorSegment {
    let range: NSRange // UIKit/NSString UTF16, never speech-text offsets.
    let speech: String
    let engine: String
    let voice: String
    let speakerKey: String
    var key: String?
    var identity: String? = nil
    var isSystem: Bool { !IrodoriConfiguration.isBufferedEngine(engine) }
    static func make(blocks: [CombinedSpeechBlock], text: String) -> [Self]? {
        guard blocks.map({ $0.displayText }).joined() == text else { return nil }
        var offset = 0
        return blocks.map { block in
            let length = block.displayText.utf16.count
            defer { offset += length }
            return Self(range: NSRange(location: offset, length: length), speech: block.speechText,
                engine: block.type, voice: block.voiceIdentifier ?? "",
                speakerKey: "\(block.type)|\(block.voiceIdentifier ?? "")|\(block.locale ?? "")", key: nil)
        }
    }
    static func fillColor(speakerKey: String, system: Bool) -> UIColor {
        if system { return UIColor.systemGray.withAlphaComponent(0.22) }
        // Deterministic across launches; Swift Hasher deliberately is not stable.
        let hash = speakerKey.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return UIColor(hue: CGFloat(hash % 360) / 360, saturation: 0.65, brightness: 0.95, alpha: 0.20)
    }
    func availableFill(ready: Set<String>) -> UIColor? {
        guard isSystem || key.map({ ready.contains($0) }) == true else { return nil }
        return Self.fillColor(speakerKey: speakerKey, system: isSystem)
    }

    private static func readerSignature(voice: String) -> String? {
        #if !os(watchOS) && !targetEnvironment(macCatalyst)
        return IrodoriVoiceAssetStore.shared.signatureForReaderColors(voiceIdentifier: voice)
        #else
        return nil
        #endif
    }
    static func resolvingPreparedKeys(_ segments: [Self],
                                      usesForegroundCPU: Bool = VoicevoxDiskCacheStore.usesIrodoriCPUInForeground,
                                      signatureForVoice: (String) -> String? = readerSignature) -> [Self] {
        var signatures: [String: String] = [:]
        var attempted: Set<String> = []
        return segments.map { original in
            var value = original
            guard !value.isSystem else { return value }
            if value.key != nil && value.identity == nil { return value }
            if value.engine == "IRODORI" {
                let signature: String?
                if let cached = signatures[value.voice] { signature = cached }
                else if attempted.insert(value.voice).inserted {
                    signature = signatureForVoice(value.voice)
                    if let signature { signatures[value.voice] = signature }
                } else { signature = nil }
                if let signature {
                    let identity = usesForegroundCPU ? "cpu:" + signature : signature
                    if value.identity == identity { return value }
                    value.identity = identity
                    value.key = VoicevoxDiskCacheStore.key(text: value.speech, preparedIrodoriSignature: signature,
                                                          irodoriCPU: usesForegroundCPU)
                } else { value.key = nil; value.identity = nil }
            } else {
                value.key = VoicevoxDiskCacheStore.key(text: value.speech, styleId: VoicevoxCore.styleId(fromVoiceIdentifier: value.voice))
            }
            return value
        }
    }
}

/// Owns only background attributes. Never sets attributedText/selection or touches shared playback.
final class ReaderAudioColorOverlay {
    typealias Availability = @Sendable (Set<String>, String, Int) -> Set<String>
    weak var textView: UITextView?
    private(set) var enabled = false
    private var active = true
    private(set) var segments: [ReaderAudioColorSegment] = []
    private(set) var snapshotCount = 0
    private(set) var attributePatchCount = 0
    private var text = "", novelID = "", chapter = 0
    private var epoch = 0
    private var task: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    private var contentObserver: NSObjectProtocol?
    private var documentValid = false
    private var expectedStorageLength = 0
    private let availability: Availability
    private var original: [(NSRange, UIColor)] = []
    private var applied: [Int: UIColor] = [:]

    init(textView: UITextView, availability: @escaping Availability = { VoicevoxCore.shared.availableAudioKeys($0, novelID: $1, chapterNumber: $2) }) {
        self.textView = textView; self.availability = availability
        observer = NotificationCenter.default.addObserver(forName: VoicevoxCacheAvailabilityChanges.notification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        contentObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: textView.textStorage, queue: .main) { [weak self] event in
            guard let storage = event.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters), let self else { return }
            self.documentValid = false; self.epoch += 1; self.task?.cancel()
        }
    }
    deinit { task?.cancel(); if let observer { NotificationCenter.default.removeObserver(observer) }; if let contentObserver { NotificationCenter.default.removeObserver(contentObserver) } }
    func setActive(_ value: Bool) {
        active = value; epoch += 1; task?.cancel()
        if value && enabled { refresh() }
    }
    func setEnabled(_ value: Bool) {
        enabled = value; epoch += 1; task?.cancel()
        if value { refresh() } else { patch([:]) }
    }
    func configure(text: String, novelID: String, chapter: Int, segments: [ReaderAudioColorSegment]) {
        epoch += 1; task?.cancel(); patch([:])
        self.text = text; self.novelID = novelID; self.chapter = chapter; self.segments = segments
        captureOriginalBackgrounds()
        if enabled { refresh() }
    }
    func baseAttributesDidReload() {
        // Called after the reader itself replaced its base attributed text.
        applied.removeAll(); captureOriginalBackgrounds()
        if enabled { refresh() }
    }
    private func captureOriginalBackgrounds() {
        original.removeAll(); documentValid = false
        guard let storage = textView?.textStorage, storage.string == text else { return }
        expectedStorageLength = storage.length; documentValid = true
        storage.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let color = value as? UIColor { original.append((range, color)) }
        }
    }
    func refresh() {
        guard enabled, active, documentValid, let view = textView, view.textStorage.length == expectedStorageLength, !segments.isEmpty else { return }
        epoch += 1; let expected = epoch
        task?.cancel()
        let source = segments, id = novelID, chapter = chapter, query = availability
        task = Task.detached(priority: .utility) { [weak self] in
            let resolved = ReaderAudioColorSegment.resolvingPreparedKeys(source)
            if Task.isCancelled { return }
            let keys = Set(resolved.compactMap(\.key))
            let ready = query(keys, id, chapter)
            if Task.isCancelled { return }
            await MainActor.run {
                guard let self, self.enabled, self.epoch == expected, self.documentValid, self.textView?.textStorage.length == self.expectedStorageLength else { return }
                self.segments = resolved; self.snapshotCount += 1
                var colors: [Int: UIColor] = [:]
                for (index, segment) in resolved.enumerated() {
                    colors[index] = segment.availableFill(ready: ready)
                }
                self.patch(colors)
            }
        }
    }
    private func patch(_ colors: [Int: UIColor]) {
        guard documentValid, let view = textView, view.textStorage.length == expectedStorageLength else { applied.removeAll(); return }
        let changed = Set(applied.keys).union(colors.keys).filter { applied[$0] != colors[$0] }
        guard !changed.isEmpty else { return }
        let selection = view.selectedRange, offset = view.contentOffset
        view.textStorage.beginEditing()
        for index in changed where segments.indices.contains(index) {
            let range = segments[index].range
            guard range.location >= 0, NSMaxRange(range) <= view.textStorage.length else { continue }
            view.textStorage.removeAttribute(.backgroundColor, range: range)
            for (baseRange, color) in original {
                let overlap = NSIntersectionRange(baseRange, range)
                if overlap.length > 0 { view.textStorage.addAttribute(.backgroundColor, value: color, range: overlap) }
            }
            if let color = colors[index] { view.textStorage.addAttribute(.backgroundColor, value: color, range: range) }
            attributePatchCount += 1
        }
        view.textStorage.endEditing(); applied = colors
        if view.selectedRange != selection { view.selectedRange = selection }
        if view.contentOffset != offset { view.setContentOffset(offset, animated: false) }
    }
}


extension SpeechViewController {
    func refreshAudioColorAvailability() {
        audioColorsEnabled = StorefrontFeaturePolicy.allowsOptionalFeatures && ReaderAudioColorPreference.enabled
        audioColorPreparationSerial += 1
        audioColorPreparation?.cancel()
        audioColorOverlay?.setEnabled(audioColorsEnabled)
        if audioColorsEnabled { prepareAudioColors() }
    }

    @objc func toggleAudioColors() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures, let textView else { return }
        audioColorsEnabled.toggle()
        ReaderAudioColorPreference.enabled = audioColorsEnabled
        audioColorPreparationSerial += 1; audioColorPreparation?.cancel()
        if audioColorOverlay == nil { audioColorOverlay = ReaderAudioColorOverlay(textView: textView) }
        audioColorOverlay?.setEnabled(audioColorsEnabled)
        if audioColorsEnabled { prepareAudioColors() }
        syncAudioColorControls()
    }
    func prepareAudioColors(story supplied: Story? = nil) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures, audioColorsEnabled, let textView, let id = storyID else { return }
        let story: Story? = supplied ?? RealmUtil.RealmBlock { RealmStoryBulk.SearchStoryWith(realm: $0, storyID: id) }
        guard let story, story.storyID == id else { return }
        if audioColorOverlay == nil { audioColorOverlay = ReaderAudioColorOverlay(textView: textView); audioColorOverlay?.setEnabled(true) }
        audioColorPreparationSerial += 1; let expected = audioColorPreparationSerial
        audioColorPreparation?.cancel()
        let targets = storySpeaker.withMoreSplitTargets, minimum = storySpeaker.moreSplitMinimumLetterCount
        audioColorOverlay?.configure(text: story.content, novelID: story.novelID, chapter: story.chapterNumber, segments: [])
        audioColorPreparation = Task.detached(priority: .utility) { [weak self] in
            let settings = StoryTextClassifier.GatherStorySpeechSettings(novelID: story.novelID)
            if Task.isCancelled { return }
            let blocks = StoryTextClassifier.CategorizeStoryText(story: story, settings: settings, withMoreSplitTargets: targets, moreSplitMinimumLetterCount: minimum)
            guard let segments = ReaderAudioColorSegment.make(blocks: blocks, text: story.content), !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, StorefrontFeaturePolicy.allowsOptionalFeatures, self.audioColorsEnabled, self.audioColorPreparationSerial == expected,
                      self.storyID == id, self.textView?.textStorage.string == story.content else { return }
                self.audioColorOverlay?.configure(text: story.content, novelID: story.novelID, chapter: story.chapterNumber, segments: segments)
            }
        }
    }
    func syncAudioColorControls() {
        let roots: [UIView] = [NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: navigationItem), bottomButtonBar].compactMap { $0 }
        let title = NSLocalizedString("ReaderAudioColors_Toggle", comment: "")
        let image = UIImage(systemName: audioColorsEnabled ? "paintpalette.fill" : "paintpalette")
        func update(_ view: UIView) {
            if let button = view as? UIButton {
                if (button.actions(forTarget: self, forControlEvent: .touchUpInside) ?? []).contains(NSStringFromSelector(#selector(toggleAudioColors))) {
                    button.setImage(image, for: .normal)
                    button.accessibilityValue = NSLocalizedString(audioColorsEnabled ? "ReaderAudioColors_On" : "ReaderAudioColors_Off", comment: "")
                    button.accessibilityTraits = audioColorsEnabled ? [.button, .selected] : [.button]
                }
                if let menu = button.menu {
                    button.menu = menu.replacingChildren(menu.children.map { element in
                        guard let action = element as? UIAction, action.identifier.rawValue == "reader.audioColors" else { return element }
                        return UIAction(title: title, image: image, identifier: action.identifier, state: audioColorsEnabled ? .on : .off) { [weak self] _ in self?.toggleAudioColors() }
                    })
                }
            }
            for child in view.subviews { update(child) }
        }
        for root in roots { update(root) }
        for button in bottomButtonBar?.buttonsForStateUpdates ?? [] { update(button) }
    }
}


/// The Web reader shares the native reader's speech segmentation, cache keys and palette.
@MainActor
final class WebReaderAudioColors {
    struct Mark: Encodable, Equatable {
        let start: Int
        let length: Int
        let color: String
        var foreground = false
    }

    private let tool: WebSpeechViewTool
    private let availability: ReaderAudioColorOverlay.Availability
    private var enabled = false
    private var showReplacements = false
    private var replacementMarks: [Mark] = []
    private var active = false
    private var input: (document: UUID, story: Story)?
    private var segments: [ReaderAudioColorSegment]?
    private var marks: [Mark] = []
    private var serial = 0
    private var task: Task<Void, Never>?

    init(tool: WebSpeechViewTool, availability: @escaping ReaderAudioColorOverlay.Availability = {
        VoicevoxCore.shared.availableAudioKeys($0, novelID: $1, chapterNumber: $2)
    }) {
        self.tool = tool
        self.availability = availability
    }

    deinit { task?.cancel() }

    static func makeMarks(segments: [ReaderAudioColorSegment], ready: Set<String>) -> [Mark] {
        segments.compactMap { segment in
            guard segment.range.length > 0, let color = segment.availableFill(ready: ready)?.cssColor else { return nil }
            return Mark(start: segment.range.location, length: segment.range.length, color: color)
        }
    }

    // Match the native Debug display: only changed fragments of changed speech blocks.
    nonisolated static func makeReplacementMarks(blocks: [CombinedSpeechBlock], text: String, color: String) -> [Mark] {
        guard blocks.map(\.displayText).joined() == text else { return [] }
        var offset = 0
        var result: [Mark] = []
        for block in blocks {
            let changed = block.displayText != block.speechText
            for fragment in block.speechBlockArray {
                let length = fragment.displayText.utf16.count
                if changed && fragment.speechText != nil && length > 0 {
                    result.append(Mark(start: offset, length: length, color: color, foreground: true))
                }
                offset += length
            }
        }
        return result
    }

    func setDocument(_ document: UUID?, story: Story?) {
        stop()
        input = nil
        segments = nil
        replacementMarks = []
        marks = []
        if let document, let story {
            input = (document, story)
            refresh()
        }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        if value { refresh() } else { stop() }
    }

    func setOptions(audio: Bool, replacements: Bool) {
        guard enabled != audio || showReplacements != replacements else { return }
        enabled = audio
        showReplacements = replacements
        stop()
        // Turning off one layer leaves the other painted while recomputing.
        if let input {
            let retained = marks.filter { $0.foreground ? replacements : audio }
            if retained != marks {
                marks = retained
                tool.paintAudioColors(document: input.document, marks: retained)
            }
        }
        refresh()
    }

    func refreshCacheAvailability() {
        if enabled { refresh() }
    }

    private func stop() {
        serial &+= 1
        task?.cancel()
    }

    func refresh() {
        guard enabled || showReplacements, active, let input, input.document == tool.audioColorDocument else { return }
        stop()
        let expected = serial
        let previous = segments
        let existingReplacementMarks = replacementMarks
        let red = UIColor.systemRed.cssColor
        let checkCache = enabled
        let includeReplacements = showReplacements
        let query = availability
        let targets = StorySpeaker.shared.withMoreSplitTargets
        let minimum = StorySpeaker.shared.moreSplitMinimumLetterCount
        task = Task.detached(priority: .utility) { [weak self] in
            let story = input.story
            let source: [ReaderAudioColorSegment]
            let replacements: [Mark]
            if let previous { source = previous; replacements = existingReplacementMarks }
            else {
                let settings = StoryTextClassifier.GatherStorySpeechSettings(novelID: story.novelID)
                let blocks = StoryTextClassifier.CategorizeStoryText(story: story, settings: settings,
                    withMoreSplitTargets: targets, moreSplitMinimumLetterCount: minimum)
                source = ReaderAudioColorSegment.make(blocks: blocks, text: story.content) ?? []
                replacements = red.map { Self.makeReplacementMarks(blocks: blocks, text: story.content, color: $0) } ?? []
            }
            guard !Task.isCancelled else { return }
            let resolved = checkCache ? ReaderAudioColorSegment.resolvingPreparedKeys(source) : source
            let ready = checkCache ? query(Set(resolved.compactMap(\.key)), story.novelID, story.chapterNumber) : []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.serial == expected, self.tool.audioColorDocument == input.document else { return }
                self.segments = resolved
                self.replacementMarks = replacements
                let background = checkCache ? Self.makeMarks(segments: resolved, ready: ready) : []
                let next = includeReplacements ? (background + replacements).sorted { $0.start < $1.start } : background
                guard next != self.marks else { return }
                self.marks = next
                self.tool.paintAudioColors(document: input.document, marks: next)
            }
        }
    }
}

enum ReaderAudioColorPreference {
    static let key = "NovelSpeaker.readerAudioColorsEnabled"
    static func read(from defaults: UserDefaults) -> Bool { defaults.bool(forKey: key) }
    static func write(_ value: Bool, to defaults: UserDefaults) { defaults.set(value, forKey: key) }
    static var enabled: Bool {
        get { read(from: .standard) }
        set { write(newValue, to: .standard) }
    }
}
