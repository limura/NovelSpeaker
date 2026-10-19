import UIKit
import RealmSwift
import CryptoKit

/// A page owns the only detector/hash pass. Taps and metadata updates use these immutable ranges.
struct ManualDialogueEditorDocument {
    let content: String
    let hash: String
    let candidates: [ManualDialogueCandidate]
    let indexByRange: [NSRange: Int]
    init(_ content: String) {
        self.content = content
        hash = ManualDialogueDetector.hash(content)
        candidates = ManualDialogueDetector.candidates(content)
        indexByRange = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($0.element.range, $0.offset) })
    }
    func candidate(atUTF16 offset: Int) -> Int? {
        var low = 0, high = candidates.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(candidates[mid].range) <= offset { low = mid + 1 } else { high = mid }
        }
        guard low < candidates.count, NSLocationInRange(offset, candidates[low].range) else { return nil }
        return low
    }
    func indices(intersecting range: NSRange) -> Range<Int> {
        var low = 0, high = candidates.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(candidates[mid].range) <= range.location { low = mid + 1 } else { high = mid }
        }
        let start = low
        while low < candidates.count && candidates[low].range.location < NSMaxRange(range) { low += 1 }
        return start..<low
    }

}

/// Derived UI colors only. People use UUIDs; direct voices keep the existing speakerID primary key.
enum ManualDialogueVisualStyle {
    static func colorPreferenceKey(novelID: String) -> String {
        "ManualDialogueColorSlots.v1." + ManualDialogueDetector.hash(novelID)
    }
    static func slots(keys: Set<String>, preserving previous: [String: Int] = [:]) -> [String: Int] {
        var result = previous.filter { (0..<12).contains($0.value) }, used = Set(result.values)
        for key in keys.subtracting(result.keys).sorted() {
            let bytes = Array(SHA256.hash(data: Data(key.utf8)))
            let seed = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let preferred = Int(seed % 12)
            let available = (0..<12).filter { !used.contains($0) }
            let slot = available.max { a, b in
                func distance(_ x: Int, _ y: Int) -> Int { let d = abs(x - y); return min(d, 12 - d) }
                let da = used.map { distance(a, $0) }.min() ?? 12
                let db = used.map { distance(b, $0) }.min() ?? 12
                if da != db { return da < db }
                let pa = (a - preferred + 12) % 12, pb = (b - preferred + 12) % 12
                return pa > pb
            } ?? preferred
            result[key] = slot; used.insert(slot)
        }
        return result
    }
    static func gutterLines(entries: [(number: Int, name: String, selected: Bool)]) -> [String] {
        guard !entries.isEmpty else { return [] }
        let names = entries.prefix(2).map { "#\($0.number)\($0.selected ? "✓" : "") \($0.name)" }
        return names + [entries.count > 2 ? "ほか\(entries.count - 2)件・全文 ▸" : "詳細 ▸"]
    }
    static func components(_ color: UIColor, traits: UITraitCollection) -> (CGFloat, CGFloat, CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b)
    }
    static func luminance(_ color: UIColor, traits: UITraitCollection) -> CGFloat {
        let (r,g,b) = components(color, traits: traits)
        func linear(_ x: CGFloat) -> CGFloat { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
    static func contrast(_ a: UIColor, _ b: UIColor, traits: UITraitCollection) -> CGFloat {
        let x = luminance(a, traits: traits), y = luminance(b, traits: traits)
        return (max(x,y) + 0.05) / (min(x,y) + 0.05)
    }
    static func ink(on background: UIColor, traits: UITraitCollection) -> UIColor {
        contrast(.black, background, traits: traits) >= contrast(.white, background, traits: traits) ? .black : .white
    }
    static func blend(_ color: UIColor, over background: UIColor, alpha: CGFloat, traits: UITraitCollection) -> UIColor {
        let (r,g,b) = components(color, traits: traits), (br,bg,bb) = components(background, traits: traits)
        return UIColor(red: r * alpha + br * (1 - alpha), green: g * alpha + bg * (1 - alpha), blue: b * alpha + bb * (1 - alpha), alpha: 1)
    }
    static func colors(slot: Int?, status: String, background: UIColor, foreground: UIColor, traits: UITraitCollection) -> (fill: UIColor, text: UIColor) {
        let base = background.resolvedColor(with: traits)
        var text = foreground.resolvedColor(with: traits)
        if contrast(text, base, traits: traits) < 4.5 { text = ink(on: base, traits: traits) }
        if status == "unassigned" {
            let fill = blend(.systemGray, over: base, alpha: luminance(base, traits: traits) < 0.25 ? 0.22 : 0.16, traits: traits)
            return (fill, contrast(text, fill, traits: traits) >= 4.5 ? text : ink(on: fill, traits: traits))
        }
        let tint: UIColor
        if status == "invalid" { tint = .systemRed }
        else if let slot { tint = UIColor(hue: CGFloat(slot) / 12, saturation: 0.78, brightness: 0.92, alpha: 1) }
        else { tint = .systemGray }
        var alpha: CGFloat = luminance(base, traits: traits) < 0.25 ? 0.36 : 0.25
        var fill = blend(tint, over: base, alpha: alpha, traits: traits)
        while contrast(text, fill, traits: traits) < 4.5 && alpha > 0.01 {
            alpha *= 0.75; fill = blend(tint, over: base, alpha: alpha, traits: traits)
        }
        if contrast(text, fill, traits: traits) < 4.5 { text = ink(on: fill, traits: traits) }
        return (fill, text)
    }
}

/// Kept by the entry screen, not a global content cache. No text or Realm objects are retained.
final class ManualDialogueEditorNavigationState {
    struct Page { let hash: String; let location: Int; let delta: CGFloat; let selected: Set<Int> }
    var novelID = ""
    var chapter = 1
    var pages: [Int: Page] = [:]
    struct RecentTargets { let hash: String; let ranges: Set<NSRange> }
    var recentTargets: [Int: RecentTargets] = [:]
    func rememberTargets(chapter: Int, document: ManualDialogueEditorDocument, indices: Set<Int>) {
        recentTargets[chapter] = RecentTargets(hash: document.hash, ranges: Set(indices.filter { document.candidates.indices.contains($0) }.map { document.candidates[$0].range }))
    }
    func recentIndices(chapter: Int, document: ManualDialogueEditorDocument) -> Set<Int>? {
        guard let recent = recentTargets[chapter] else { return nil }
        guard recent.hash == document.hash, !recent.ranges.isEmpty,
              recent.ranges.allSatisfy({ document.indexByRange[$0] != nil }) else {
            recentTargets.removeValue(forKey: chapter); return nil
        }
        return Set(recent.ranges.compactMap { document.indexByRange[$0] })
    }
    func save(chapter: Int, page: Page) {
        self.chapter = chapter
        if pages[chapter] == nil && pages.count >= 12, let evicted = pages.keys.sorted().first {
            pages.removeValue(forKey: evicted); recentTargets.removeValue(forKey: evicted)
        }
        pages[chapter] = page
    }
}

private final class ManualDialogueQuoteElement: UIAccessibilityElement {
    weak var editor: ManualDialogueViewController?
    let index: Int
    init(editor: ManualDialogueViewController, index: Int) {
        self.editor = editor; self.index = index
        super.init(accessibilityContainer: editor.documentView)
        accessibilityIdentifier = "ManualDialogueCandidate-\(index)"
        accessibilityTraits = .button
    }
    override var accessibilityFrame: CGRect {
        get { editor?.accessibilityFrame(index) ?? .zero }
        set { }
    }
    override func accessibilityActivate() -> Bool { editor?.toggle(index); return true }
}

private final class ManualDialogueTextView: UITextView {
    var didLayout: (() -> Void)?
    private var editorElements: [Any]?
    // UITextView otherwise supplies its own paragraph elements and ignores assigned container values.
    override var accessibilityElements: [Any]? {
        get { editorElements }
        set { editorElements = newValue }
    }
    override func accessibilityElementCount() -> Int { editorElements?.count ?? 0 }
    override func accessibilityElement(at index: Int) -> Any? {
        guard let elements = editorElements, elements.indices.contains(index) else { return nil }
        return elements[index]
    }
    override func index(ofAccessibilityElement element: Any) -> Int {
        editorElements?.firstIndex { ($0 as AnyObject) === (element as AnyObject) } ?? NSNotFound
    }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard direction == .up || direction == .down else { return super.accessibilityScroll(direction) }
        let step = bounds.height * 0.8 * (direction == .down ? 1.0 : -1.0)
        let lower = -adjustedContentInset.top
        let upper = max(lower, contentSize.height - bounds.height + adjustedContentInset.bottom)
        let y = min(upper, max(lower, contentOffset.y + step))
        guard abs(y - contentOffset.y) > 1 else { return false }
        setContentOffset(CGPoint(x: 0, y: y), animated: false)
        didLayout?()
        UIAccessibility.post(notification: .pageScrolled, argument: "本文をスクロールしました")
        return true
    }
    override func layoutSubviews() { super.layoutSubviews(); didLayout?() }
}

/// Each name has its own single-line label: a long first name cannot consume the second row.
private final class ManualDialogueGutterButton: UIButton {
    private let stack = UIStackView()
    private let rows = (0..<3).map { _ in UILabel() }
    var displayedLines: [String] = []
    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical; stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false; stack.isUserInteractionEnabled = false
        addSubview(stack)
        for (i,label) in rows.enumerated() {
            label.font = .systemFont(ofSize: i == 2 ? 9 : 10, weight: .medium)
            label.numberOfLines = 1; label.lineBreakMode = .byTruncatingTail; label.textColor = .systemBlue
            stack.addArrangedSubview(label)
        }
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3), stack.topAnchor.constraint(equalTo: topAnchor, constant: 3), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)])
        layer.cornerRadius = 5; isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func setLines(_ lines: [String]) {
        displayedLines = lines; accessibilityLabel = lines.joined(separator: "。")
        for (i,label) in rows.enumerated() { label.isHidden = i >= lines.count; label.text = i < lines.count ? lines[i] : nil }
    }
}

final class ManualDialogueViewController: UIViewController, RealmObserverResetDelegate, UITextViewDelegate, UIGestureRecognizerDelegate {
    static func makeForReader(storyID: String, state: ManualDialogueEditorNavigationState) -> ManualDialogueViewController? {
        let novel = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        let chapter = RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID)
        guard !novel.isEmpty, chapter > 0 else { return nil }
        if state.novelID == novel { state.chapter = chapter }
        let screen = ManualDialogueViewController(style: .insetGrouped)
        screen.navigationState = state; screen.novelID = novel; screen.chapterNumber = chapter
        return screen
    }
    static func openFromReader(_ reader: UIViewController, storyID: String, state: ManualDialogueEditorNavigationState) {
        guard let navigation = reader.navigationController, navigation.topViewController === reader,
              let screen = makeForReader(storyID: storyID, state: state) else { return }
        RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
        navigation.pushViewController(screen, animated: true)
    }

    var novelID = ""
    var chapterNumber = 1
    var navigationState = ManualDialogueEditorNavigationState()
    fileprivate let documentView = ManualDialogueTextView()
    private struct Person: Equatable { let id: String; let name: String; let speakerID: String }
    private struct Assignment: Equatable { let id: String; let range: NSRange; let hash: String; let kind: String; let personID: String; let speakerID: String }
    private var document: ManualDialogueEditorDocument?
    private var candidates: [ManualDialogueCandidate] { document?.candidates ?? [] }
    private var contentHash: String { document?.hash ?? "" }
    private var people: [Person] = []
    private var voices: [(String, SpeakerSetting)] = []
    private var activeByRange: [NSRange: Assignment] = [:]
    private var stale: [Assignment] = []
    private var selected = Set<Int>()
    private var lastChapter = 1
    private let preview = SpeechBlockSpeaker()
    private var tokens: [NotificationToken] = []
    private var toolbarWasHidden = true
    private var capturedToolbarState = false
    private var pendingReveal: Int?
    private let previousButton = UIButton(type: .system)
    private let assignButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let actionBar = UIStackView()
    private let selectionOutline = CAShapeLayer()
    private let invalidOutline = CAShapeLayer()
    private var peopleByID: [String: Person] = [:]
    private var voiceIDs = Set<String>()
    private var colorSlots: [String: Int] = [:]
    private var preparation = UUID()
    private var quoteElements: [ManualDialogueQuoteElement] = []
    private var bodyElement: UIAccessibilityElement?
    private var visibleAccessibilityIndices: [Int] = []
    private var gutterButtons: [ManualDialogueGutterButton] = []
    private var restoreBarAppearance: (() -> Void)?
    private var readerColorDiagnostics: (UIColor?, UIColor?) = (nil, nil)
    private var updatingGutter = false
    private var metadataChanged: (() -> Void)?
    private let clearButton = UIButton(type: .system)
    private var baseAttributes: [NSAttributedString.Key: Any] = [:]
    private var displaySignature = ""
    private var foreground = UIColor.label
    private var loading = false
    // Instrumentation for regression tests: selection must never perform document preparation.
    private(set) var preparationCount = 0
    private(set) var attributePatchCount = 0

    convenience init(style: UITableView.Style) { self.init(nibName: nil, bundle: nil) }
    override func viewDidLoad() {
        super.viewDidLoad()
        if navigationState.novelID == novelID { chapterNumber = navigationState.chapter }
        else { navigationState.novelID = novelID; navigationState.chapter = chapterNumber; navigationState.pages.removeAll(); navigationState.recentTargets.removeAll() }
        view.backgroundColor = .systemBackground
        documentView.accessibilityIdentifier = "ManualDialogueDocument"
        documentView.isEditable = false; documentView.isSelectable = false
        documentView.delegate = self
        // This text view is already constrained inside the parent's safe area.
        documentView.contentInsetAdjustmentBehavior = .never
        documentView.textContainerInset = UIEdgeInsets(top: 16, left: 100, bottom: 32, right: 12)
        documentView.alwaysBounceVertical = true
        documentView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(documentView)
        clearButton.setTitle("選択をすべて解除", for: .normal)
        clearButton.accessibilityIdentifier = "ManualDialogueClearSelection"
        clearButton.accessibilityHint = "保存済みの割り当ては変更しません"
        clearButton.addTarget(self, action: #selector(clearSelection), for: .touchUpInside)
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(clearButton)
        actionBar.axis = .horizontal; actionBar.distribution = .fillEqually; actionBar.spacing = 4
        actionBar.backgroundColor = .secondarySystemBackground
        clearButton.backgroundColor = .secondarySystemBackground
        for (button, title, action) in [(previousButton, "前ページ", #selector(previousPage)), (assignButton, "割り当て（0）", #selector(assignSelected)), (nextButton, "次ページ", #selector(nextPage))] {
            button.setTitle(title, for: .normal); button.titleLabel?.font = .systemFont(ofSize: 15)
            button.titleLabel?.adjustsFontSizeToFitWidth = true; button.titleLabel?.minimumScaleFactor = 0.75
            button.addTarget(self, action: action, for: .touchUpInside); actionBar.addArrangedSubview(button)
        }
        assignButton.accessibilityIdentifier = "ManualDialogueAssign"
        actionBar.accessibilityIdentifier = "ManualDialogueActionBar"
        actionBar.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(actionBar)
        selectionOutline.fillColor = UIColor.clear.cgColor; selectionOutline.lineWidth = 2.8; selectionOutline.lineJoin = .round
        selectionOutline.zPosition = 10; documentView.layer.addSublayer(selectionOutline)
        invalidOutline.fillColor = UIColor.clear.cgColor; invalidOutline.lineWidth = 1.8; invalidOutline.lineDashPattern = [4,3]
        invalidOutline.zPosition = 9; documentView.layer.addSublayer(invalidOutline)
        NSLayoutConstraint.activate([
            documentView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: view.leadingAnchor), documentView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            documentView.bottomAnchor.constraint(equalTo: clearButton.topAnchor),
            clearButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            clearButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            clearButton.heightAnchor.constraint(equalToConstant: 44), clearButton.bottomAnchor.constraint(equalTo: actionBar.topAnchor),
            actionBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor), actionBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor), actionBar.heightAnchor.constraint(equalToConstant: 48)])
        let peopleItem = UIBarButtonItem(title: "人物・声", style: .plain, target: self, action: #selector(openPeople))
        let labelsItem = UIBarButtonItem(title: "一覧", style: .plain, target: self, action: #selector(openAllLabels))
        labelsItem.accessibilityLabel = "セリフの割り当て一覧"
        navigationItem.rightBarButtonItems = [peopleItem, labelsItem]
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapDocument(_:)))
        tap.delegate = self; documentView.addGestureRecognizer(tap)
        documentView.didLayout = { [weak self] in self?.updateGutter() }
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        RestartObservers()
    }
    deinit { RealmObserverHandler.shared.RemoveDelegate(delegate: self) }
    func StopObservers() { tokens.removeAll(); preparation = UUID() }
    func RestartObservers() {
        StopObservers()
        preparePage()
        RealmUtil.RealmBlock { realm in
            tokens = [realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@", novelID).observe { [weak self] change in
                if case .update = change { self?.refreshMetadata() }
            }, realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@", novelID).observe { [weak self] change in
                if case .update = change { self?.refreshMetadata() }
            }, realm.objects(RealmSpeakerSetting.self).observe { [weak self] change in
                if case .update = change { self?.refreshMetadata() }
            }, realm.objects(RealmStoryBulk.self).filter("novelID = %@", novelID).observe { [weak self] change in
                if case .update = change { self?.savePosition(); self?.preparePage() }
            }, realm.objects(RealmDisplaySetting.self).observe { [weak self] change in
                if case .update = change { self?.applyDisplayStyle() }
            }, realm.objects(RealmGlobalState.self).observe { [weak self] change in
                if case .update = change { self?.applyDisplayStyle() }
            }]
        }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !capturedToolbarState { toolbarWasHidden = navigationController?.isToolbarHidden ?? true; capturedToolbarState = true }
        applySemanticBars()
        navigationController?.setToolbarHidden(true, animated: animated)
        if document != nil { refreshMetadata(); applyDisplayStyle() }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard document != nil else { return }
        if let index = pendingReveal {
            pendingReveal = nil; revealLine(index)
        } else if let position = navigationState.pages[chapterNumber] {
            restorePosition(position)
        }
        updateGutter(); recordFeedbackGeometry()
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); savePosition(); preview.StopSpeech()
        navigationController?.setToolbarHidden(toolbarWasHidden, animated: animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { restoreBarAppearance?(); restoreBarAppearance = nil }
    }
    private func applySemanticBars() {
        let nav = navigationController?.navigationBar, tab = tabBarController?.tabBar
        if restoreBarAppearance == nil {
            let ns = nav?.standardAppearance.copy() as? UINavigationBarAppearance
            let ne = nav?.scrollEdgeAppearance, nc = nav?.compactAppearance, nce = nav?.compactScrollEdgeAppearance
            let nt = nav?.tintColor, nb = nav?.barTintColor, nbg = nav?.backgroundColor, nstyle = nav?.barStyle ?? .default
            let na = nav?.titleTextAttributes, nla = nav?.largeTitleTextAttributes
            let ts = tab?.standardAppearance.copy() as? UITabBarAppearance, te = tab?.scrollEdgeAppearance
            let tt = tab?.tintColor, tu = tab?.unselectedItemTintColor, tb = tab?.barTintColor, tbg = tab?.backgroundColor, tstyle = tab?.barStyle ?? .default
            restoreBarAppearance = { [weak nav, weak tab] in
                if let ns { nav?.standardAppearance = ns }; nav?.scrollEdgeAppearance = ne; nav?.compactAppearance = nc; nav?.compactScrollEdgeAppearance = nce
                nav?.tintColor = nt; nav?.barTintColor = nb; nav?.backgroundColor = nbg; nav?.barStyle = nstyle; nav?.titleTextAttributes = na; nav?.largeTitleTextAttributes = nla
                if let ts { tab?.standardAppearance = ts }; tab?.scrollEdgeAppearance = te
                tab?.tintColor = tt; tab?.unselectedItemTintColor = tu; tab?.barTintColor = tb; tab?.backgroundColor = tbg; tab?.barStyle = tstyle
            }
        }
        let appearance = UINavigationBarAppearance(); appearance.configureWithDefaultBackground()
        nav?.standardAppearance = appearance; nav?.scrollEdgeAppearance = appearance; nav?.compactAppearance = appearance; nav?.compactScrollEdgeAppearance = appearance
        nav?.barTintColor = nil; nav?.backgroundColor = .clear; nav?.barStyle = .default; nav?.tintColor = .systemBlue
        nav?.titleTextAttributes = [.foregroundColor: UIColor.label]; nav?.largeTitleTextAttributes = [.foregroundColor: UIColor.label]
        let tabs = UITabBarAppearance(); tabs.configureWithDefaultBackground()
        tab?.standardAppearance = tabs; tab?.scrollEdgeAppearance = tabs
        tab?.barTintColor = nil; tab?.backgroundColor = .clear; tab?.barStyle = .default; tab?.tintColor = .systemBlue; tab?.unselectedItemTintColor = nil
    }
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        let anchor = capturePosition()
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.restorePosition(anchor) }
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if isViewLoaded {
            if previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) == true { displaySignature = ""; applyDisplayStyle() }
            updateGutter()
        }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews(); recordFeedbackGeometry()
    }
    private func recordFeedbackGeometry() {
        #if DEBUG && targetEnvironment(simulator)
        guard ManualDialogueUITestFixture.enabled, ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingFeedback"), let window = view.window else { return }
        func frame(_ v: UIView?) -> String { guard let v else { return "none" }; return String(describing: v.convert(v.bounds, to: window)) }
        var values: [String: Any] = ["safeBottom": view.safeAreaInsets.bottom, "root": frame(view), "document": frame(documentView),
            "toolbar": frame(navigationController?.toolbar), "tabs": frame(tabBarController?.tabBar),
            "contentHeight": documentView.contentSize.height, "adjustedTop": documentView.adjustedContentInset.top, "adjustedBottom": documentView.adjustedContentInset.bottom, "offsetY": documentView.contentOffset.y, "textHeight": documentView.bounds.height,
            "prepareCount": preparationCount, "patchCount": attributePatchCount, "quotes": candidates.count]
        values["slots"] = colorSlots
        func rgb(_ color: UIColor) -> String { let (r,g,b) = ManualDialogueVisualStyle.components(color, traits: traitCollection); return String(format: "%.4f/%.4f/%.4f", Double(r), Double(g), Double(b)) }
        values["editorBackground"] = rgb(documentView.backgroundColor ?? .systemBackground)
        values["semanticBackground"] = rgb(.systemBackground)
        values["editorForeground"] = rgb(foreground)
        values["gutterLines"] = gutterButtons.filter { !$0.isHidden }.map { $0.displayedLines }
        values["storedReaderBackground"] = readerColorDiagnostics.0.map(rgb) ?? "nil"
        values["storedReaderForeground"] = readerColorDiagnostics.1.map(rgb) ?? "nil"
        values["selected"] = selected.count
        values["outlineBounds"] = String(describing: selectionOutline.path?.boundingBox ?? .zero)
        values["invalidOutlineBounds"] = String(describing: invalidOutline.path?.boundingBox ?? .zero)
        values["actionBar"] = frame(actionBar)
        values["colors"] = candidates.prefix(12).enumerated().map { i, _ -> [String: Any] in
            let a = assignment(i), c = appearance(a)
            let (r,g,b) = ManualDialogueVisualStyle.components(c.fill, traits: traitCollection)
            return ["index": i, "status": status(a), "identity": colorKey(a) ?? "none", "slot": colorKey(a).flatMap { colorSlots[$0] } ?? -1,
                "fill": String(format: "%.4f/%.4f/%.4f", Double(r), Double(g), Double(b)), "contrast": Double(ManualDialogueVisualStyle.contrast(c.text, c.fill, traits: traitCollection))]
        }
        view.accessibilityIdentifier = "ManualDialogueGeometry"
        if let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), let string = String(data: data, encoding: .utf8) { view.accessibilityValue = string }
        #endif
    }
    private func preparePage() {
        loading = true; updateControls()
        let token = UUID(); preparation = token
        let novel = novelID, requestedChapter = chapterNumber
        title = "本文を準備中…"
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var content = "", lastChapter = 1
            RealmUtil.RealmBlock { realm in
                lastChapter = RealmNovel.SearchNovelWith(realm: realm, novelID: novel)?.lastChapterNumber ?? 1
                let page = min(max(1, requestedChapter), max(1, lastChapter))
                content = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: novel, chapterNumber: page))?.content ?? ""
            }
            let document = ManualDialogueEditorDocument(content)
            DispatchQueue.main.async {
                guard let self, self.preparation == token else { return }
                self.preparationCount += 1
                self.lastChapter = max(1, lastChapter); self.chapterNumber = min(max(1, requestedChapter), self.lastChapter)
                self.document = document
                _ = self.navigationState.recentIndices(chapter: self.chapterNumber, document: document)
                let saved = self.navigationState.pages[self.chapterNumber]
                self.selected = saved?.hash == document.hash ? saved!.selected.filter { document.candidates.indices.contains($0) } : []
                self.documentView.text = document.content
                self.activeByRange.removeAll()
                self.quoteElements = document.candidates.indices.map { ManualDialogueQuoteElement(editor: self, index: $0) }
                self.loading = false; self.displaySignature = ""
                self.setupAccessibility(); self.applyDisplayStyle(); self.refreshMetadata(force: true)
                self.title = "人物・セリフ \(self.chapterNumber)/\(self.lastChapter)"
                self.restorePosition(saved?.hash == document.hash ? saved : nil)
                #if DEBUG && targetEnvironment(simulator)
                if ManualDialogueUITestFixture.enabled, ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingBottom"), let last = self.candidates.last {
                    self.documentView.layoutManager.ensureLayout(for: self.documentView.textContainer)
                    self.documentView.scrollRangeToVisible(last.range); self.documentView.layoutIfNeeded()
                    let bottom = max(-self.documentView.adjustedContentInset.top, self.documentView.contentSize.height - self.documentView.bounds.height + self.documentView.adjustedContentInset.bottom)
                    self.documentView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                }
                #endif
                self.recordFeedbackGeometry()
            }
        }
    }
    private func refreshMetadata(force: Bool = false) {
        guard let document else { return }
        let oldPeople = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        let oldVoiceIDs = Set(voices.map { $0.0 })
        let old = activeByRange
        var saved: [Assignment] = []
        var colorKeys = Set<String>()
        RealmUtil.RealmBlock { realm in
            people = realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@", novelID)
                .map { Person(id: $0.id, name: $0.name, speakerID: $0.speakerID) }.sorted { $0.name < $1.name }
            voices = realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND type != 'IRODORI'")
                .map { ($0.name, SpeakerSetting(from: $0)) }.sorted { $0.0 < $1.0 }
            peopleByID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) }); voiceIDs = Set(voices.map { $0.0 })
            // Novel-wide referenced identities: neither current page nor display-name ordering participates.
            let references = realm.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND novelID = %@ AND (kind = 'person' OR kind = 'speaker')", novelID).distinct(by: ["kind", "personID", "speakerID"])
            colorKeys = Set(references.compactMap { a -> String? in
                if a.kind == "person", !a.personID.isEmpty { return "person:" + a.personID }
                if a.kind == "speaker", !a.speakerID.isEmpty { return "speaker:" + a.speakerID }
                return nil
            })
            saved = realm.objects(RealmManualDialogueAssignment.self)
                .filter("isDeleted = false AND novelID = %@ AND chapterNumber = %@", novelID, chapterNumber)
                .sorted(byKeyPath: "updatedDate", ascending: false)
                .map { Assignment(id: $0.id, range: NSRange(location: $0.location, length: $0.length), hash: $0.contentHash, kind: $0.kind, personID: $0.personID, speakerID: $0.speakerID) }
        }
        activeByRange.removeAll(); stale.removeAll()
        for a in saved {
            if a.hash == document.hash && document.indexByRange[a.range] != nil {
                if activeByRange[a.range] == nil { activeByRange[a.range] = a }
            } else { stale.append(a) }
        }
        let newPeople = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        let changedPeople = Set(oldPeople.keys).union(newPeople.keys).filter { oldPeople[$0] != newPeople[$0] }
        let changedVoices = oldVoiceIDs.symmetricDifference(voiceIDs)
        // A local, append-only UI ledger. Removing or changing assignments never reallocates an identity.
        let preferenceKey = ManualDialogueVisualStyle.colorPreferenceKey(novelID: novelID)
        let previousSlots = UserDefaults.standard.dictionary(forKey: preferenceKey) as? [String: Int] ?? [:]
        let seeded = ManualDialogueVisualStyle.slots(keys: colorKeys, preserving: previousSlots)
        let newSlots = ManualDialogueVisualStyle.slots(keys: Set(people.map { "person:" + $0.id }), preserving: seeded)
        if newSlots != previousSlots { UserDefaults.standard.set(newSlots, forKey: preferenceKey) }
        let changedColorKeys = Set(colorSlots.keys).union(newSlots.keys).filter { colorSlots[$0] != newSlots[$0] }
        colorSlots = newSlots
        var changed = Set<Int>()
        for range in Set(old.keys).union(activeByRange.keys) {
            let a = activeByRange[range]
            if force || old[range] != a || a.map({ changedPeople.contains($0.personID) || changedVoices.contains($0.speakerID) || changedVoices.contains(newPeople[$0.personID]?.speakerID ?? "") || changedColorKeys.contains(colorKey($0) ?? "") }) == true {
                if let i = document.indexByRange[range] { changed.insert(i) }
            }
        }
        if force { changed.formUnion(candidates.indices) }
        patch(changed); updateControls(); metadataChanged?()
    }
    private func applyDisplayStyle() {
        guard document != nil else { return }
        var font = UIFont.systemFont(ofSize: 18), spacing: CGFloat = 2
        let bg = UIColor.systemBackground, fg = UIColor.label
        RealmUtil.RealmBlock { realm in
            if let global = RealmGlobalState.GetInstanceWith(realm: realm) {
                if let settings = global.defaultDisplaySettingWith(realm: realm) { font = settings.font; spacing = settings.lineSpacingDisplayValue }
                #if DEBUG && targetEnvironment(simulator)
                if ManualDialogueUITestFixture.enabled { readerColorDiagnostics = (global.backgroundColor, global.foregroundColor) }
                #endif
            }
        }
        let signature = "\(font.fontName)/\(font.pointSize)/\(spacing)/\(bg)/\(fg)"
        guard signature != displaySignature else { return }
        let anchor = capturePosition(); displaySignature = signature; foreground = fg
        let paragraph = NSMutableParagraphStyle(); paragraph.lineSpacing = spacing
        baseAttributes = [.font: font, .paragraphStyle: paragraph, .foregroundColor: fg]
        documentView.backgroundColor = bg; view.backgroundColor = bg
        if documentView.textStorage.length > 0 { documentView.textStorage.setAttributes(baseAttributes, range: NSRange(location: 0, length: documentView.textStorage.length)) }
        patch(Set(candidates.indices)); restorePosition(anchor)
    }
    private func assignment(_ index: Int) -> Assignment? { activeByRange[candidates[index].range] }
    private func label(_ a: Assignment?) -> String {
        guard let a else { return "未割り当て（既存設定を使用）" }
        switch a.kind {
        case "normal": return "通常会話音声（明示指定）"
        case "person":
            guard let p = peopleByID[a.personID] else { return "人物なし・要確認" }
            return "人物: \(p.name) / \(voiceLabel(p.speakerID))"
        case "speaker": return "話者: \(voiceLabel(a.speakerID))"
        default: return "要確認"
        }
    }
    private func shortLabel(_ a: Assignment?) -> String {
        guard let a else { return "未割り当て" }
        if a.kind == "normal" { return "通常会話" }
        if a.kind == "person" { return peopleByID[a.personID]?.name ?? "人物なし" }
        return "声: \(a.speakerID)"
    }
    private func colorKey(_ a: Assignment?) -> String? {
        guard let a else { return nil }
        return a.kind == "person" ? "person:" + a.personID : a.kind == "speaker" ? "speaker:" + a.speakerID : nil
    }
    private func status(_ a: Assignment?) -> String {
        guard let a else { return "unassigned" }
        if a.kind == "normal" { return "normal" }
        if a.kind == "person", let person = peopleByID[a.personID], voiceIDs.contains(person.speakerID) { return "assigned" }
        if a.kind == "speaker", voiceIDs.contains(a.speakerID) { return "assigned" }
        return "invalid"
    }
    private func appearance(_ a: Assignment?) -> (fill: UIColor, text: UIColor) {
        ManualDialogueVisualStyle.colors(slot: colorKey(a).flatMap { colorSlots[$0] }, status: status(a), background: documentView.backgroundColor ?? .systemBackground, foreground: foreground, traits: traitCollection)
    }
    private func voiceLabel(_ id: String) -> String {
        voices.contains(where: { $0.0 == id }) ? id : "未設定・削除済み・Irodori対象外（要確認）"
    }
    private func patch(_ indices: Set<Int>) {
        guard !indices.isEmpty else { return }
        documentView.textStorage.beginEditing()
        for index in indices where candidates.indices.contains(index) {
            let a = assignment(index), range = candidates[index].range
            var attributes = baseAttributes
            let colors = appearance(a)
            attributes[.backgroundColor] = colors.fill
            attributes[.foregroundColor] = colors.text
            if selected.contains(index) {
                attributes[.underlineStyle] = NSUnderlineStyle.double.rawValue
                attributes[.underlineColor] = foreground
            }
            documentView.textStorage.setAttributes(attributes, range: range)
            attributePatchCount += 1
            let element = quoteElements[index]
            element.accessibilityLabel = "\(label(a))。\(candidates[index].text)。\(selected.contains(index) ? "選択中" : "未選択")"
            element.accessibilityTraits = selected.contains(index) ? [.button, .selected] : .button
            element.accessibilityHint = "ダブルタップで選択を切り替え。割り当てボタンでまとめて変更できます"
            element.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "名前全文とセリフの対応を確認") { [weak self] _ in self?.openLabels([index]); return true },
                UIAccessibilityCustomAction(name: "割り当てを変更") { [weak self] _ in
                    guard let self else { return false }; self.selectForAction(index); self.assignSelected(); return true
                },
                UIAccessibilityCustomAction(name: "このセリフの選択を解除") { [weak self] _ in
                    guard let self else { return false }; self.selected.remove(index); self.patch([index]); self.updateControls(); return true
                },
                UIAccessibilityCustomAction(name: "保存済みの割り当てを解除") { [weak self] _ in
                    guard let self else { return false }; self.confirmClearAssignment(index); return true
                }]
        }
        documentView.textStorage.endEditing()
        updateGutter()
    }
    private func setupAccessibility() {
        let body = UIAccessibilityElement(accessibilityContainer: documentView)
        body.accessibilityLabel = "本文"; body.accessibilityValue = document?.content; body.accessibilityTraits = .staticText
        body.accessibilityFrameInContainerSpace = CGRect(x: 100, y: 0, width: max(1, documentView.bounds.width - 112), height: 32)
        documentView.isAccessibilityElement = false
        bodyElement = body
        visibleAccessibilityIndices = []
        documentView.accessibilityElements = [body]
    }
    private func selectForAction(_ index: Int) {
        selected.insert(index); patch([index]); updateControls()
    }
    func toggle(_ index: Int) {
        guard !loading, candidates.indices.contains(index) else { return }
        if !selected.insert(index).inserted { selected.remove(index) }
        patch([index]); updateControls()
    }
    @objc private func clearSelection() {
        let previous = selected; selected.removeAll(); patch(previous); updateControls()
    }
    private func confirmClearAssignment(_ index: Int) {
        let alert = UIAlertController(title: "保存済みの割り当てを解除", message: "このセリフを未割り当てに戻します。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "解除", style: .destructive) { [weak self] _ in self?.assignRanges([index], kind: nil) })
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    private func updateControls() {
        assignButton.setTitle("割り当て（\(selected.count)）", for: .normal)
        assignButton.isEnabled = !loading && !selected.isEmpty
        previousButton.isEnabled = !loading && chapterNumber > 1
        nextButton.isEnabled = !loading && chapterNumber < lastChapter
        clearButton.isEnabled = !loading && !selected.isEmpty
        recordFeedbackGeometry()
    }
    @objc private func previousPage() { if chapterNumber > 1 { savePosition(); chapterNumber -= 1; preparePage() } }
    @objc private func nextPage() { if chapterNumber < lastChapter { savePosition(); chapterNumber += 1; preparePage() } }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !(touch.view is UIControl) }
    @objc private func tapDocument(_ gesture: UITapGestureRecognizer) {
        guard let document, !loading else { return }
        let point = gesture.location(in: documentView)
        let p = CGPoint(x: point.x - documentView.textContainerInset.left, y: point.y - documentView.textContainerInset.top)
        let manager = documentView.layoutManager
        let glyph = manager.glyphIndex(for: p, in: documentView.textContainer)
        guard glyph < manager.numberOfGlyphs, manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: documentView.textContainer).insetBy(dx: -1, dy: -1).contains(p) else { return }
        let character = manager.characterIndexForGlyph(at: glyph)
        guard let index = document.candidate(atUTF16: character) else { return }
        toggle(index)
    }
    fileprivate func accessibilityFrame(_ index: Int) -> CGRect {
        guard candidates.indices.contains(index) else { return .zero }
        return documentView.convert(firstRect(index), to: nil)
    }
    private func firstRect(_ index: Int) -> CGRect {
        let manager = documentView.layoutManager
        let glyph = manager.glyphRange(forCharacterRange: NSRange(location: candidates[index].range.location, length: 1), actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyph, in: documentView.textContainer)
        return rect.offsetBy(dx: documentView.textContainerInset.left, dy: documentView.textContainerInset.top)
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateGutter(); recordFeedbackGeometry() }
    private func updateGutter() {
        guard !updatingGutter, let document, !loading, documentView.bounds.width > 0 else { return }
        updatingGutter = true; defer { updatingGutter = false }
        let manager = documentView.layoutManager
        let visibleRect = documentView.bounds.offsetBy(dx: -documentView.textContainerInset.left, dy: -documentView.textContainerInset.top)
        let glyphs = manager.glyphRange(forBoundingRect: visibleRect, in: documentView.textContainer)
        let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let visibleIndices = Array(document.indices(intersecting: chars))
        if visibleIndices != visibleAccessibilityIndices, let bodyElement {
            visibleAccessibilityIndices = visibleIndices
            documentView.accessibilityElements = [bodyElement] + visibleIndices.map { quoteElements[$0] }
        }
        var groups: [(CGFloat, [Int])] = []
        for index in visibleIndices {
            let y = max(documentView.bounds.minY + 4, firstRect(index).minY)
            if let last = groups.last, y - last.0 < 48 { groups[groups.count - 1].1.append(index) }
            else { groups.append((y, [index])) }
        }
        while gutterButtons.count < groups.count {
            let button = ManualDialogueGutterButton(frame: .zero)
            documentView.addSubview(button); gutterButtons.append(button)
        }
        for (i, button) in gutterButtons.enumerated() {
            button.isHidden = i >= groups.count
            button.removeAction(identifiedBy: UIAction.Identifier("quote"), for: .touchUpInside)
            if i >= groups.count { continue }
            let (y, indices) = groups[i]
            let entries = indices.map { index -> (number: Int, name: String, selected: Bool) in
                let a = assignment(index)
                let name = a == nil ? "未割当" : (status(a) == "invalid" ? "⚠ " : "") + shortLabel(a)
                return (index + 1, name, selected.contains(index))
            }
            button.setLines(ManualDialogueVisualStyle.gutterLines(entries: entries))
            button.accessibilityIdentifier = "ManualDialogueGutter-\(indices[0])"
            button.backgroundColor = UIColor.secondarySystemBackground
            button.frame = CGRect(x: 4, y: y, width: 90, height: 44)
            button.addAction(UIAction(title: "", identifier: UIAction.Identifier("quote")) { [weak self] _ in
                guard let self else { return }
                self.openLabels(indices)
            }, for: .touchUpInside)
        }
        // Viewport-only paths: neither font metrics nor the original text storage are changed.
        let path = UIBezierPath(), invalidPath = UIBezierPath()
        for index in visibleIndices {
            let isSelected = selected.contains(index), isInvalid = status(assignment(index)) == "invalid"
            guard isSelected || isInvalid else { continue }
            let range = NSIntersectionRange(candidates[index].range, chars)
            let glyphRange = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            manager.enumerateEnclosingRects(forGlyphRange: glyphRange, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: documentView.textContainer) { rect, _ in
                let r = rect.offsetBy(dx: self.documentView.textContainerInset.left - self.documentView.bounds.minX, dy: self.documentView.textContainerInset.top - self.documentView.bounds.minY).insetBy(dx: -2, dy: -1)
                let rectangle = UIBezierPath(roundedRect: r, cornerRadius: 3)
                if isSelected { path.append(rectangle) }
                if isInvalid { invalidPath.append(rectangle) }
            }
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        invalidOutline.frame = documentView.bounds; invalidOutline.path = invalidPath.cgPath
        let base = documentView.backgroundColor ?? .systemBackground
        invalidOutline.strokeColor = (ManualDialogueVisualStyle.contrast(.systemRed, base, traits: traitCollection) >= 3 ? UIColor.systemRed : ManualDialogueVisualStyle.ink(on: base, traits: traitCollection)).resolvedColor(with: traitCollection).cgColor
        selectionOutline.frame = documentView.bounds
        selectionOutline.path = path.cgPath
        selectionOutline.strokeColor = ManualDialogueVisualStyle.ink(on: documentView.backgroundColor ?? .systemBackground, traits: traitCollection).cgColor
        CATransaction.commit()
    }
    @objc private func openAllLabels() { openLabels(Array(candidates.indices)) }
    private func openLabels(_ indices: [Int]) {
        let screen = ManualDialogueLabelsViewController(style: .insetGrouped); screen.editor = self; screen.indices = indices
        metadataChanged = { [weak screen] in screen?.reloadMetadata() }
        navigationController?.pushViewController(screen, animated: true)
    }
    fileprivate var candidateCount: Int { candidates.count }
    fileprivate func labelRow(_ index: Int) -> (title: String, text: String, selected: Bool) {
        let a = assignment(index)
        return ("#\(index + 1) \(status(a) == "invalid" ? "⚠ 要確認・" : "")\(label(a))", candidates[index].text + "\n前後：" + candidates[index].context, selected.contains(index))
    }
    fileprivate var selectedCount: Int { selected.count }
    fileprivate var canReselectRecentTargets: Bool {
        guard !loading, let document else { return false }
        return navigationState.recentIndices(chapter: chapterNumber, document: document) != nil
    }
    fileprivate func reselectRecentTargets() {
        guard !loading, let document, let indices = navigationState.recentIndices(chapter: chapterNumber, document: document) else { return }
        let previous = selected; selected = indices
        patch(previous.union(indices)); updateControls(); savePosition()
        navigationController?.popViewController(animated: true)
    }
    fileprivate func selectAndReveal(_ index: Int) {
        guard candidates.indices.contains(index), !loading else { return }
        selectForAction(index); pendingReveal = index
        navigationController?.popViewController(animated: true)
    }
    private func revealLine(_ index: Int) {
        guard candidates.indices.contains(index) else { return }
        let manager = documentView.layoutManager
        let first = NSRange(location: candidates[index].range.location, length: 1)
        manager.ensureLayout(forCharacterRange: first)
        let glyph = manager.glyphIndexForCharacter(at: first.location)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        documentView.layoutIfNeeded()
        let maxY = max(0, documentView.contentSize.height - documentView.bounds.height)
        documentView.setContentOffset(CGPoint(x: 0, y: min(maxY, max(0, rect.minY))), animated: false)
        updateGutter(); savePosition()
        if UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .layoutChanged, argument: quoteElements[index]) }
    }
    private func capturePosition() -> ManualDialogueEditorNavigationState.Page? {
        guard let document, documentView.textStorage.length > 0 else { return nil }
        let manager = documentView.layoutManager
        let point = CGPoint(x: 0, y: max(0, documentView.contentOffset.y - documentView.textContainerInset.top))
        let glyph = manager.glyphIndex(for: point, in: documentView.textContainer)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let char = manager.characterIndexForGlyph(at: glyph)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return .init(hash: document.hash, location: char, delta: documentView.contentOffset.y - rect.minY - documentView.textContainerInset.top, selected: selected)
    }
    private func restorePosition(_ page: ManualDialogueEditorNavigationState.Page?) {
        documentView.layoutIfNeeded()
        guard let page, page.hash == contentHash, page.location < documentView.textStorage.length else {
            documentView.setContentOffset(CGPoint(x: 0, y: -documentView.adjustedContentInset.top), animated: false); return
        }
        let manager = documentView.layoutManager
        manager.ensureLayout(forCharacterRange: NSRange(location: page.location, length: 1))
        let glyph = manager.glyphIndexForCharacter(at: page.location)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let y = rect.minY + documentView.textContainerInset.top + page.delta
        let maxY = max(-documentView.adjustedContentInset.top, documentView.contentSize.height - documentView.bounds.height + documentView.adjustedContentInset.bottom)
        documentView.setContentOffset(CGPoint(x: 0, y: min(max(-documentView.adjustedContentInset.top, y), maxY)), animated: false)
    }
    private func savePosition() {
        if let page = capturePosition() { navigationState.save(chapter: chapterNumber, page: page) }
    }
    @objc private func openPeople() {
        savePosition()
        let screen = ManualDialoguePeopleViewController(style: .insetGrouped)
        screen.editor = self
        metadataChanged = { [weak screen] in screen?.tableView.reloadData() }
        navigationController?.pushViewController(screen, animated: true)
    }
    fileprivate func peopleRows() -> [(String, String)] { people.map { ($0.name, voiceLabel($0.speakerID)) } }
    fileprivate func staleRows() -> [String] { stale.map { label($0) } }
    fileprivate func peopleAction(_ index: Int) { if people.indices.contains(index) { editPerson(people[index]) } }
    fileprivate func removeStale(_ index: Int) {
        guard stale.indices.contains(index) else { return }; let id = stale[index].id
        let alert = UIAlertController(title: "失効した記録を解除", message: "以前の本文への指定を削除します。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "解除", style: .destructive) { [weak self] _ in
            self?.write { realm in if let a = realm.object(ofType: RealmManualDialogueAssignment.self, forPrimaryKey: id) { RealmUtil.Delete(realm: realm, model: a) } }
        }); alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    @discardableResult
    private func write(_ body: (Realm) -> Void) -> Bool {
        preview.StopSpeech()
        let reader = StorySpeaker.shared
        if RealmStoryBulk.StoryIDToNovelID(storyID: reader.storyID) == novelID {
            RealmUtil.RealmBlock { realm in reader.StopSpeech(realm: realm, stopAudioSession: true) }
            reader.isNeedApplySpeechConfigs = true
        }
        var succeeded = false
        RealmUtil.RealmBlock { realm in
            do {
                #if DEBUG && targetEnvironment(simulator)
                if ManualDialogueUITestFixture.enabled && ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingSaveFailure") {
                    throw NSError(domain: "ManualDialogueUITest", code: 1)
                }
                #endif
                try realm.write { body(realm) }; succeeded = true
            } catch { succeeded = false }
        }
        guard succeeded else {
            let alert = UIAlertController(title: "保存できませんでした", message: "選択を保持しています。もう一度お試しください。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "閉じる", style: .cancel)); showEditor(alert)
            return false
        }
        if VoicevoxCacheGenerator.shared.runningNovelID == novelID {
            VoicevoxCacheGenerator.shared.stop(reason: .stoppedAutomatically("人物・セリフの割り当てが変更されたため"))
        }
        refreshMetadata(); return true
    }
    @objc fileprivate func addPerson() { nameDialog(person: nil) }
    private func nameDialog(person: Person?) {
        let alert = UIAlertController(title: person == nil ? "人物追加" : "名前を編集", message: nil, preferredStyle: .alert)
        alert.addTextField { $0.placeholder = "人物名"; $0.text = person?.name; $0.clearButtonMode = .whileEditing; $0.accessibilityIdentifier = "ManualDialoguePersonName" }
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self, let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            self.write { realm in
                let p = person.flatMap { realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: $0.id) } ?? RealmManualDialoguePerson()
                p.novelID = self.novelID; p.name = name; p.updatedDate = Date(); realm.add(p, update: .modified)
            }
        }); alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    private func showEditor(_ alert: UIAlertController) {
        // UIAlertAction dismisses its sheet after its handler returns. Wait for that transition
        // before presenting the next editor, so it cannot be dismissed by the old action.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let presenter = self.navigationController?.topViewController ?? self
            if let current = presenter.presentedViewController {
                if current.isBeingDismissed, let transition = current.transitionCoordinator {
                    transition.animate(alongsideTransition: nil) { [weak self] _ in self?.showEditor(alert) }
                } else {
                    current.dismiss(animated: false) { [weak self] in self?.showEditor(alert) }
                }
            } else { presenter.present(alert, animated: false) }
        }
    }
    private func sheet(_ title: String) -> UIAlertController {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        let source = navigationController?.topViewController?.view ?? view!
        alert.popoverPresentationController?.sourceView = source
        alert.popoverPresentationController?.sourceRect = CGRect(x: source.bounds.midX, y: source.bounds.midY, width: 1, height: 1)
        return alert
    }
    private func editPerson(_ person: Person) {
        let alert = sheet(person.name)
        alert.addAction(UIAlertAction(title: "名前を編集", style: .default) { [weak self] _ in self?.nameDialog(person: person) })
        alert.addAction(UIAlertAction(title: "声を選択", style: .default) { [weak self] _ in self?.chooseVoice(person: person) })
        if let voice = voices.first(where: { $0.0 == person.speakerID })?.1 {
            alert.addAction(UIAlertAction(title: "試聴", style: .default) { [weak self] _ in self?.audition(voice) })
        }
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    private func chooseVoice(person: Person) {
        let alert = sheet("\(person.name)の声")
        for (id, _) in voices {
            alert.addAction(UIAlertAction(title: id, style: .default) { [weak self] _ in
                self?.write { realm in
                    if let p = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: person.id) { p.speakerID = id; p.updatedDate = Date() }
                }
            })
        }
        alert.addAction(UIAlertAction(title: "話者設定を作成・編集", style: .default) { [weak self] _ in self?.openSpeakerSettings() })
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    private func audition(_ voice: SpeakerSetting) {
        VoicevoxCacheGenerator.shared.stop(reason: .stoppedAutomatically("人物の声を試聴するため"))
        RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
        preview.StopSpeech()
        preview.SetText(content: "こんにちは。この声で読み上げます。", withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max,
            defaultSpeaker: voice, sectionConfigList: [], waitConfigList: [], sortedSpeechModArray: [])
        preview.StartSpeech()
    }
    @objc private func assignSelected() {
        guard !selected.isEmpty else { return }
        let alert = sheet("\(selected.count)件に割り当て")
        alert.addAction(UIAlertAction(title: "通常会話音声（明示指定）", style: .default) { [weak self] _ in self?.assign(kind: "normal") })
        for p in people {
            alert.addAction(UIAlertAction(title: "人物: \(p.name)", style: .default) { [weak self] _ in self?.assign(kind: "person", personID: p.id) })
        }
        for (id, _) in voices {
            alert.addAction(UIAlertAction(title: "話者: \(id)", style: .default) { [weak self] _ in self?.assign(kind: "speaker", speakerID: id) })
        }
        alert.addAction(UIAlertAction(title: "解除（未割り当てに戻す）", style: .destructive) { [weak self] _ in self?.assign(kind: nil) })
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); showEditor(alert)
    }
    private func assign(kind: String?, personID: String = "", speakerID: String = "") {
        assignRanges(selected, kind: kind, personID: personID, speakerID: speakerID)
    }
    private func assignRanges(_ indices: Set<Int>, kind: String?, personID: String = "", speakerID: String = "") {
        guard !loading, let document else { return }
        let validIndices = indices.filter { candidates.indices.contains($0) }
        guard !validIndices.isEmpty else { return }
        let ranges = validIndices.map { candidates[$0].range }
        let succeeded = write { realm in
            // One page query, then indexed lookups for the batch. No body read/hash/detection.
            let rows = Array(realm.objects(RealmManualDialogueAssignment.self).filter("isDeleted = false AND novelID = %@ AND chapterNumber = %@ AND contentHash = %@", novelID, chapterNumber, contentHash))
            let byRange = Dictionary(grouping: rows, by: { NSRange(location: $0.location, length: $0.length) })
            for range in ranges {
                let existing = byRange[range] ?? [], id = existing.first?.id
                for a in existing { RealmUtil.Delete(realm: realm, model: a) }
                guard let kind else { continue }
                let a = RealmManualDialogueAssignment(); a.id = id ?? UUID().uuidString
                a.novelID = novelID; a.chapterNumber = chapterNumber; a.contentHash = contentHash
                a.location = range.location; a.length = range.length; a.kind = kind
                a.personID = personID; a.speakerID = speakerID; a.updatedDate = Date()
                realm.add(a, update: .modified)
            }
        }
        if succeeded {
            navigationState.rememberTargets(chapter: chapterNumber, document: document, indices: validIndices)
            clearSelection(); savePosition(); metadataChanged?()
        }
    }
    fileprivate func openSpeakerSettings() {
        savePosition()
        navigationController?.pushViewController(SpeakerSettingsViewController(), animated: true)
    }
    fileprivate func returnedToPeople() { refreshMetadata() }
}

private final class ManualDialogueLabelsViewController: UITableViewController {
    weak var editor: ManualDialogueViewController?
    var indices: [Int] = []
    private let recentButton = UIButton(type: .system)
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.accessibilityIdentifier = "ManualDialogueLabels"
        recentButton.setTitle("直前の対象を再選択", for: .normal)
        recentButton.accessibilityIdentifier = "ManualDialogueReselectRecent"
        recentButton.accessibilityHint = "このページで直前に保存した対象の選択だけを復元します。割り当ては変更しません"
        recentButton.addTarget(self, action: #selector(reselectRecent), for: .touchUpInside)
        recentButton.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 48)
        recentButton.autoresizingMask = [.flexibleWidth]
        tableView.tableHeaderView = recentButton
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 100
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "本文へ戻る", style: .done, target: self, action: #selector(done))
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); navigationController?.setToolbarHidden(true, animated: animated); reloadMetadata()
    }
    fileprivate func reloadMetadata() {
        indices.removeAll { $0 >= (editor?.candidateCount ?? 0) }
        updateTitle(); tableView.reloadData()
    }
    private func updateTitle() {
        title = "詳細（\(editor?.selectedCount ?? 0)件選択）"
        recentButton.isEnabled = editor?.canReselectRecentTargets == true
    }
    @objc private func reselectRecent() { editor?.reselectRecentTargets() }
    @objc private func done() { navigationController?.popViewController(animated: true) }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        "名前とセリフは全文表示。内容の行で選択切替、その下の「本文で確認」から該当箇所へ移動。"
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { indices.count * 2 }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let index = indices[path.row / 2]
        if path.row % 2 == 1 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.textLabel?.text = "↳ セリフ#\(index + 1)を選択して本文で確認"
            cell.textLabel?.numberOfLines = 0; cell.textLabel?.textColor = view.tintColor
            cell.accessibilityIdentifier = "ManualDialogueReveal-\(index)"; cell.accessibilityTraits = .button
            cell.accessoryType = .disclosureIndicator
            return cell
        }
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        guard let editor else { return cell }
        let row = editor.labelRow(index)
        cell.textLabel?.text = row.title; cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0; cell.detailTextLabel?.text = row.text
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.accessibilityIdentifier = "ManualDialogueLabel-\(index)"
        cell.accessibilityLabel = row.title + "。" + row.text + (row.selected ? "。選択中" : "。未選択")
        cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
        cell.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "選択して本文で確認") { [weak editor] _ in editor?.selectAndReveal(index); return true }]
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: false)
        let index = indices[path.row / 2]
        if path.row % 2 == 1 { editor?.selectAndReveal(index) }
        else { editor?.toggle(index); tableView.reloadRows(at: [path], with: .none); updateTitle() }
    }
}

private final class ManualDialoguePeopleViewController: UITableViewController {
    weak var editor: ManualDialogueViewController?
    override func viewDidLoad() {
        super.viewDidLoad(); title = "人物・声"
        tableView.accessibilityIdentifier = "ManualDialoguePeople"
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 64
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "人物追加", style: .plain, target: self, action: #selector(addPerson))
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); navigationController?.setToolbarHidden(true, animated: animated)
        editor?.returnedToPeople(); tableView.reloadData()
    }
    @objc private func addPerson() { editor?.addPerson() }
    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? editor?.peopleRows().count ?? 0 : section == 1 ? 1 : editor?.staleRows().count ?? 0
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 0 ? "人物（名前・声・試聴）" : section == 1 ? "声の設定" : (editor?.staleRows().isEmpty == false ? "本文変更により失効・要確認" : nil)
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? "声がない場合は話者設定を作成して戻り、人物の「声を選択」で指定してください。システム音声・VOICEVOXが対象です。Irodoriは人物別割り当て未対応です。" : nil
    }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0; cell.detailTextLabel?.numberOfLines = 0; cell.accessoryType = .disclosureIndicator
        if path.section == 0, let row = editor?.peopleRows()[path.row] { cell.textLabel?.text = row.0; cell.detailTextLabel?.text = row.1 }
        else if path.section == 1 { cell.textLabel?.text = "話者設定を作成・編集"; cell.accessibilityIdentifier = "ManualDialogueSpeakerSettings" }
        else { cell.textLabel?.text = editor?.staleRows()[path.row]; cell.detailTextLabel?.text = "以前の本文への指定です。現在の本文には適用しません。タップで記録を解除。" }
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        if path.section == 0 { editor?.peopleAction(path.row) }
        else if path.section == 1 { editor?.openSpeakerSettings() }
        else { editor?.removeStale(path.row) }
    }
}

/// A dedicated simulator-only fixture, with network/cloud startup bypassed. Never enabled on devices.
enum ManualDialogueUITestFixture {
    static var enabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITesting")
        #else
        return false
        #endif
    }
    #if DEBUG && targetEnvironment(simulator)
    static func root() -> UIViewController {
        RealmUtil.SetIsUseCloudRealm(isUse: false)
        let novelID = "manual-dialogue-ui-test"
        RealmUtil.RealmBlock { realm in
            _ = try? NovelSpeakerUtility.repairRequiredSettings(realm: realm)
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset"), let global = RealmGlobalState.GetInstanceWith(realm: realm) {
                RealmUtil.WriteWith(realm: realm) { _ in global.backgroundColor = nil; global.foregroundColor = nil }
            }
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset") {
                UserDefaults.standard.removeObject(forKey: ManualDialogueVisualStyle.colorPreferenceKey(novelID: novelID))
                RealmUtil.WriteWith(realm: realm) { realm in
                    realm.delete(realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@", novelID))
                    realm.delete(realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@", novelID))
                    realm.delete(realm.objects(RealmStoryBulk.self).filter("novelID = %@", novelID))
                    if let novel = realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID) { realm.delete(novel) }
                }
            }
            if realm.object(ofType: RealmNovel.self, forPrimaryKey: novelID) == nil {
                RealmUtil.WriteWith(realm: realm) { realm in
                    let novel = RealmNovel(); novel.novelID = novelID; novel.title = "手動割り当て検証"; novel.type = .UserCreated
                    let id = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                    novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 2)
                    novel.m_readingChapterStoryID = id
                    realm.add(novel)
                    let voice = RealmSpeakerSetting(); voice.name = "検証用システム音声"; voice.type = "AVSpeechSynthesizer"
                    realm.add(voice, update: .modified)
                    let buffered = RealmSpeakerSetting(); buffered.name = "検証用VOICEVOX"; buffered.type = "VOICEVOX"; buffered.voiceIdentifier = "2"
                    realm.add(buffered, update: .modified)
                    let hidden = RealmSpeakerSetting(); hidden.name = "検証用Irodori非対応"; hidden.type = "IRODORI"
                    realm.add(hidden, update: .modified)
                    let prefix = ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingLong") ? String(repeating: "😀検証用の地の文と「長文のセリフ」です。\n", count: 1200) : ""
                    RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "検証ページ", content: prefix + "😀地の文。「最初のセリフです」 前後の文脈。『二つ目のセリフです』\n「外側『内側』終わり」", novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                    RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "次のページ", content: "別のページ。\n「ページを切り替えました」", novelID: novelID, chapterNumber: 2, downloadDate: Date()))
                    if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingFeedback") {
                        let two = ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingTwoLabels")
                        let text = (two ? "「甲」『乙』\n\n\n「丙」\n\n\n" : "「甲」『乙』「丙」\n") + "「丁」『戊』「己」\n「通常」『未割当』「無効」\n「長名人物四」『長名人物五』「長名人物六」\n" + String(repeating: "検証用の地の文。「長いページの会話です」\n", count: 180) + "末尾。「最後の検証セリフです」"
                        RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "小画面と割り当て表示", content: text, novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                        var names = ["エリザベート・フォン・ローゼンベルク", "アレクサンドラ・フォン・ヴィンターフェルト", "クリスティアーネ・フォン・ヴァルトシュタイン", "マクシミリアーネ・フォン・リヒテンシュタイン", "フリーデリケ・フォン・ヴォルフェンビュッテル", "マルガレーテ・フォン・ブランデンブルク"]
                        if two { names[1] = "アンリ王子" }
                        let ids = ["00000000-0000-4000-8000-000000000004", "00000000-0000-4000-8000-000000000006", "00000000-0000-4000-8000-000000000014", "00000000-0000-4000-8000-000000000016", "00000000-0000-4000-8000-000000000018", "00000000-0000-4000-8000-000000000021"]
                        for i in 0..<6 { let p = RealmManualDialoguePerson(); p.id = ids[i]; p.novelID = novelID; p.name = names[i]; p.speakerID = voice.name; realm.add(p, update: .modified) }
                        let invalid = RealmManualDialoguePerson(); invalid.id = "FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF"; invalid.novelID = novelID; invalid.name = "未設定の人物"; realm.add(invalid, update: .modified)
                        for i in 1...3 { let v = RealmSpeakerSetting(); v.name = "検証用直接話者\(i)"; v.type = "AVSpeechSynthesizer"; realm.add(v, update: .modified) }
                        let ranges = ManualDialogueDetector.candidates(text), hash = ManualDialogueDetector.hash(text)
                        for i in [0,1,2,3,4,5,6,8,9,10,11] {
                            let a = RealmManualDialogueAssignment(); a.novelID = novelID; a.chapterNumber = 1; a.contentHash = hash; a.location = ranges[i].range.location; a.length = ranges[i].range.length
                            if i < 3 { a.kind = "person"; a.personID = ids[i] }
                            else if i < 6 { a.kind = "speaker"; a.speakerID = "検証用直接話者\(i - 2)" }
                            else if i == 6 { a.kind = "normal" }
                            else if i == 8 { a.kind = "person"; a.personID = invalid.id }
                            else { a.kind = "person"; a.personID = ids[i - 6] }
                            realm.add(a, update: .modified)
                        }
                    }

                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingCustomBackground") {
            RealmUtil.RealmBlock { realm in
                if let global = RealmGlobalState.GetInstanceWith(realm: realm) { RealmUtil.WriteWith(realm: realm) { _ in
                    global.backgroundColor = UIColor(red: 0.13, green: 0.20, blue: 0.32, alpha: 1)
                    global.foregroundColor = UIColor(red: 1, green: 0.94, blue: 0.77, alpha: 1)
                } }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingBlackReader") {
            RealmUtil.RealmBlock { realm in if let global = RealmGlobalState.GetInstanceWith(realm: realm) { RealmUtil.WriteWith(realm: realm) { _ in global.backgroundColor = .black; global.foregroundColor = .white } } }
        }
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReader") {
            let id = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 2)
            StorySpeaker.shared.storyID = id
            let reader: UIViewController
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReaderWeb") {
                let web = ManualDialogueReaderWebFixture(); web.targetStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1); reader = web
            } else {
                let normal = ManualDialogueReaderNormalFixture(); normal.storyID = id; reader = normal
            }
            return UINavigationController(rootViewController: reader)
        }
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingDetail") {
            let detail = NovelDetailViewController(); detail.novelID = novelID
            return UINavigationController(rootViewController: detail)
        }
        let screen = ManualDialogueViewController(style: .insetGrouped); screen.novelID = novelID
        let navigation = UINavigationController(rootViewController: screen)
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingTabs") {
            let tabs = TraitOverrideTabBarController()
            navigation.tabBarItem = UITabBarItem(title: "本棚", image: UIImage(systemName: "books.vertical"), tag: 0)
            let web = UIViewController(); web.view.backgroundColor = .systemBackground; web.tabBarItem = UITabBarItem(title: "Web取込", image: UIImage(systemName: "globe"), tag: 1)
            let settings = UIViewController(); settings.view.backgroundColor = .systemBackground; settings.tabBarItem = UITabBarItem(title: "設定", image: UIImage(systemName: "gear"), tag: 2)
            tabs.viewControllers = [navigation, web, settings]; tabs.tabBar.accessibilityIdentifier = "ManualDialogueFixtureTabs"
            return tabs
        }
        return navigation
    }
    #endif
}


#if DEBUG && targetEnvironment(simulator)
// Reader button/navigation harness. It uses production factories, bars, menus and entry selectors,
// while avoiding unrelated web loading and bookshelf/cloud setup in synthetic UI tests.
private enum ManualDialogueReaderButtonsFixture {
    static let novelID = "manual-dialogue-ui-test"
    static var settings: [SpeechViewButtonSetting] {
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReaderOverflow") {
            return [.manualDialogue, .search, .searchByText, .backup, .detail, .edit, .addPageToOtherNovel, .skipBackward, .skipForward, .showTableOfContents, .voicevoxCacheGeneration, .speechStop].map { SpeechViewButtonSetting(type:$0,isOn:true) }
        }
        return [SpeechViewButtonSetting(type:.manualDialogue,isOn:true)]
    }
    static func installBottom(on reader: UIViewController, buttons:[UIButton]) {
        reader.title = "本文・検証 2/2"
        reader.view.backgroundColor = .systemBackground
        let label = UILabel(frame:CGRect(x:20,y:130,width:320,height:80)); label.text = "現在ページ2の本文・ボタン経路の検証"; label.numberOfLines = 0
        reader.view.addSubview(label)
        let bar = SpeechViewBottomButtonBar(); reader.view.addSubview(bar)
        NSLayoutConstraint.activate([bar.leadingAnchor.constraint(equalTo:reader.view.safeAreaLayoutGuide.leadingAnchor,constant:8),bar.trailingAnchor.constraint(equalTo:reader.view.safeAreaLayoutGuide.trailingAnchor,constant:-8),bar.bottomAnchor.constraint(equalTo:reader.view.safeAreaLayoutGuide.bottomAnchor,constant:-12)])
        bar.setButtons(buttons)
    }
}
private final class ManualDialogueReaderNormalFixture: SpeechViewController {
    override func loadView() {
        view = UIView(); let text = UITextView(); view.addSubview(text); textView = text
    }
    override func viewDidLoad() {
        ManualDialogueReaderButtonsFixture.installBottom(on:self,buttons:createSpeechViewButtonArray(novelID:ManualDialogueReaderButtonsFixture.novelID,novelType:.UserCreated,aliveButtonSettings:ManualDialogueReaderButtonsFixture.settings,buttonSize:28,isForBottomBar:true))
    }
    override func viewWillAppear(_ animated:Bool) {}
    override func viewDidAppear(_ animated:Bool) { forceUpdateUpperButtons() }
    override func viewWillDisappear(_ animated:Bool) {}
    override func viewDidDisappear(_ animated:Bool) {}
    override func viewDidLayoutSubviews() {}
    override func forceUpdateUpperButtons() {
        assignUpperButtons(novelID:ManualDialogueReaderButtonsFixture.novelID,novelType:.UserCreated,aliveButtonSettings:ManualDialogueReaderButtonsFixture.settings)
    }
}
private final class ManualDialogueReaderWebFixture: WebSpeechViewController {
    override func loadView() { view = UIView() }
    override func viewDidLoad() {
        ManualDialogueReaderButtonsFixture.installBottom(on:self,buttons:createSpeechViewButtonArray(novelID:ManualDialogueReaderButtonsFixture.novelID,novelType:.UserCreated,aliveButtonSettings:ManualDialogueReaderButtonsFixture.settings,buttonSize:28,isForBottomBar:true))
    }
    override func viewWillAppear(_ animated:Bool) {}
    override func viewDidAppear(_ animated:Bool) { forceUpdateUpperButtons() }
    override func viewWillDisappear(_ animated:Bool) {}
    override func viewDidDisappear(_ animated:Bool) {}
    override func viewDidLayoutSubviews() {}
    override func forceUpdateUpperButtons() {
        assignUpperButtons(novelID:ManualDialogueReaderButtonsFixture.novelID,novelType:.UserCreated,aliveButtonSettings:ManualDialogueReaderButtonsFixture.settings)
    }
}
#endif
