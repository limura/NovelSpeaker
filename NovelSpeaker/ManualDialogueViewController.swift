import UIKit
import SwiftUI
import RealmSwift
import CryptoKit
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
import ImageIO
import CloudKit

/// A page owns the only detector/hash pass. Taps and metadata updates use these immutable ranges.
struct ManualDialogueEditorDocument {
    let content: String
    let hash: String
    let rule: DialogueDetectionRule
    var selectionIdentity: String { rule == .japanese ? hash : hash + "|" + rule.rawValue }
    let candidates: [ManualDialogueCandidate]
    let indexByRange: [NSRange: Int]
    init(_ content: String, rule: DialogueDetectionRule = .japanese) {
        self.rule = rule
        self.content = content
        hash = ManualDialogueDetector.hash(content)
        candidates = ManualDialogueDetector.candidates(content, rule: rule)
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

/// Display-only paragraph breaks and heading slots. Source positions remain the
/// authority for selection, persistence, playback and resume.
private struct DialogueDisplayProjection {
    let text: String
    let quotes: [NSRange]
    let headings: [Int]
    private let insertions: [(source:Int, display:Int, length:Int)]

    init(_ document: ManualDialogueEditorDocument) {
        let original = document.content as NSString
        var text = "", length = 0, cursor = 0
        var quotes: [NSRange] = [], headings: [Int] = []
        var insertions: [(source:Int, display:Int, length:Int)] = []
        func appendSource(_ end: Int) {
            let count = end - cursor
            text += original.substring(with:NSRange(location:cursor,length:count))
            length += count
            cursor = end
        }
        func insert(_ value: String) {
            let count = value.utf16.count
            insertions.append((cursor,length,count))
            length += count
            text += value
        }
        for candidate in document.candidates {
            appendSource(candidate.range.location)
            if length > 0 && text.last?.isNewline != true { insert("\n") }
            headings.append(length)
            insert("\u{00A0}\n")
            quotes.append(NSRange(location:length,length:candidate.range.length))
            appendSource(NSMaxRange(candidate.range))
            if cursor < original.length, original.character(at:cursor) != 10,
               original.character(at:cursor) != 13 { insert("\n") }
        }
        appendSource(original.length)
        self.text = text
        self.quotes = quotes
        self.headings = headings
        self.insertions = insertions
    }

    func displayOffset(_ source:Int) -> Int {
        source + insertions.prefix { $0.source <= source }.reduce(0) { $0 + $1.length }
    }

    func sourceOffset(_ display:Int) -> Int {
        var removed = 0
        for insertion in insertions {
            if display < insertion.display { break }
            if display < insertion.display + insertion.length { return insertion.source }
            removed += insertion.length
        }
        return max(0, display - removed)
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
        return names + [entries.count > 2 ? String(format: NSLocalizedString("IrodoriL10n_More_full_text", value: "More: %@ · full text ▸", comment: "Irodori and AI interface"), String(describing: entries.count - 2)) : NSLocalizedString("IrodoriL10n_Details", value: "Details ▸", comment: "Irodori and AI interface")]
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
    static func conflictText(on background: UIColor, traits: UITraitCollection) -> UIColor {
        let reds = [UIColor(red: 0.48, green: 0.02, blue: 0.07, alpha: 1),
                    UIColor(red: 1.0, green: 0.82, blue: 0.84, alpha: 1)]
        return reds.max { contrast($0, background, traits: traits) < contrast($1, background, traits: traits) } ?? .systemRed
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
    struct Page {
        let hash: String
        let location: Int
        let displayLocation: Int?
        let delta: CGFloat
        let selected: Set<Int>

        init(hash: String, location: Int, displayLocation: Int? = nil, delta: CGFloat, selected: Set<Int>) {
            self.hash = hash; self.location = location; self.displayLocation = displayLocation
            self.delta = delta; self.selected = selected
        }
    }
    var novelID = ""
    var chapter = 1
    var pages: [Int: Page] = [:]
    struct RecentTargets { let hash: String; let ranges: Set<NSRange> }
    var recentTargets: [Int: RecentTargets] = [:]
    func rememberTargets(chapter: Int, document: ManualDialogueEditorDocument, indices: Set<Int>) {
        recentTargets[chapter] = RecentTargets(hash: document.selectionIdentity, ranges: Set(indices.filter { document.candidates.indices.contains($0) }.map { document.candidates[$0].range }))
    }
    func recentIndices(chapter: Int, document: ManualDialogueEditorDocument) -> Set<Int>? {
        guard let recent = recentTargets[chapter] else { return nil }
        guard recent.hash == document.selectionIdentity, !recent.ranges.isEmpty,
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
    override var accessibilityActivationPoint: CGPoint {
        get { editor?.accessibilityActivationPoint(index) ?? .zero }
        set { }
    }
    override func accessibilityActivate() -> Bool { editor?.activateDialogue(index); return true }
}

final class ManualDialogueTextView: UITextView {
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
        let percent = Int(((y - lower) / max(1, upper - lower) * 100).rounded())
        UIAccessibility.post(notification: .pageScrolled, argument: String(format: NSLocalizedString("Dialogue_AccessibilityScroll", value: "Text scrolled, %d percent", comment: ""), percent))
        return true
    }
    override func layoutSubviews() { super.layoutSubviews(); didLayout?() }
}

struct ManualDialogueAvatarStyle: Codable, Hashable {
    enum Shape: String, Codable, CaseIterable { case rounded, circle, square }
    enum Eyewear: String, Codable, CaseIterable {
        case none, round, square, fox, monocle
        var title:String {
            switch self {
            case .none:return NSLocalizedString("Dialogue_EyewearNone",value:"None",comment:"")
            case .round:return NSLocalizedString("Dialogue_EyewearRound",value:"Round",comment:"")
            case .square:return NSLocalizedString("Dialogue_EyewearSquare",value:"Square",comment:"")
            case .fox:return NSLocalizedString("Dialogue_EyewearFox",value:"Fox",comment:"")
            case .monocle:return NSLocalizedString("Dialogue_EyewearMonocle",value:"Monocle",comment:"")
            }
        }
    }
    var artwork: Int
    var shape: Shape = .rounded
    var background = 0xffffff
    var ink = 0x000000
    var face = 0xffffff
    var border: Int? = nil
    // Only consulted for an optional cutout underlay. Both nil and false
    // mean that the skin area follows the background color.
    var faceColorEnabled: Bool? = false
    var userImageID: UUID? = nil
    var eyewear: Eyewear? = nil

    static func color(_ value: Int) -> UIColor {
        UIColor(red: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
    static func rgb(_ color: UIColor) -> Int {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return 0 }
        func byte(_ value: CGFloat) -> Int { Int((max(0, min(1, value)) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }

    static func decode(_ json: String) -> Self? {
        guard !json.isEmpty, json.utf8.count <= 1024,
              let value = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
            value.userImageID != nil || ManualDialogueAvatar.isSelectable(value.artwork) else { return nil }
        return value
    }
}

/// User-verified, straight-from-source frame paths, defined on the original
/// 1000-square portrait canvas including transparent margins. No face
/// inference, image resampling, or per-artwork transforms at runtime.
enum ManualDialogueEyewear {
    private struct Command:Decodable {
        let op:String,points:[CGFloat]
        init(from decoder:Decoder)throws {
            var c=try decoder.unkeyedContainer();op=try c.decode(String.self);var values:[CGFloat]=[]
            while !c.isAtEnd{values.append(try c.decode(CGFloat.self))}
            let arity=["M":2,"L":2,"Q":4,"C":6,"Z":0]
            guard arity[op]==values.count,values.allSatisfy({$0.isFinite}) else{throw DecodingError.dataCorruptedError(in:c,debugDescription:"Invalid eyewear path command")};points=values
        }
    }
    private struct Stroke:Decodable {let width:CGFloat,commands:[Command]}
    private struct DataSet:Decodable {let viewBox:[Int],fill:String,lineCap:String,lineJoin:String,portraits:[String:[String:[Stroke]]]}
    private static let paths:[String:[String:[Stroke]]] = {
        guard let data=NSDataAsset(name:"DialogueAvatarEyewear")?.data,let result=try? JSONDecoder().decode(DataSet.self,from:data),result.viewBox==[0,0,1000,1000],result.fill=="none",result.lineCap=="round",result.lineJoin=="round" else{return [:]}
        return result.portraits.filter{_,styles in Set(styles.keys)==Set(["round","square","fox","monocle"]) && styles.values.allSatisfy{!$0.isEmpty && $0.allSatisfy{$0.width.isFinite && $0.width>0 && $0.width<=25}}}
    }()
    static var supportedArtworks:Set<Int>{Set(paths.keys.compactMap(Int.init))}
    static func supports(_ style:ManualDialogueAvatarStyle)->Bool{style.userImageID==nil && paths[String(format:"%02d",style.artwork)] != nil}
    static func effective(_ style:ManualDialogueAvatarStyle)->ManualDialogueAvatarStyle.Eyewear {supports(style) ? style.eyewear ?? .none : .none}
    static func draw(_ style:ManualDialogueAvatarStyle,in rect:CGRect,color:UIColor){
        let kind=effective(style);guard kind != .none,let strokes=paths[String(format:"%02d",style.artwork)]?[kind.rawValue] else{return}
        let scale=rect.width/1000
        color.setStroke()
        for stroke in strokes {
            let path=UIBezierPath();path.lineCapStyle = .round;path.lineJoinStyle = .round;path.lineWidth=stroke.width*scale
            for command in stroke.commands {
                func point(_ i:Int)->CGPoint{CGPoint(x:rect.minX+command.points[i]*scale,y:rect.minY+command.points[i+1]*scale)}
                switch command.op {
                case "M":path.move(to:point(0))
                case "L":path.addLine(to:point(0))
                case "Q":path.addQuadCurve(to:point(2),controlPoint:point(0))
                case "C":path.addCurve(to:point(4),controlPoint1:point(0),controlPoint2:point(2))
                case "Z":path.close()
                default:break
                }
            }
            path.stroke()
        }
    }
}

/// A single normalized state drives the controls, gesture geometry and the
/// pixel-aligned square used for both preview and final export.
struct ManualDialogueCropState: Equatable {
    var zoom = 1.0
    var x = 0.0
    var y = 0.0

    private static func clamp(_ value: Double,_ lower: Double,_ upper: Double) -> Double {
        min(upper,max(lower,value))
    }
    private func side(_ size:CGSize) -> Double {
        Double(min(size.width,size.height))/Self.clamp(zoom,1,4)
    }
    private func origin(_ size:CGSize,side:Double) -> CGPoint {
        CGPoint(x:(Double(size.width)-side)*(Self.clamp(x,-1,1)+1)/2,
                y:(Double(size.height)-side)*(Self.clamp(y,-1,1)+1)/2)
    }
    private mutating func setOrigin(_ point:CGPoint,size:CGSize,side:Double) {
        func normalized(_ offset:CGFloat,_ extent:CGFloat) -> Double {
            let available = Double(extent)-side
            guard available > 0 else { return 0 }
            return Self.clamp(2*Double(offset)/available-1,-1,1)
        }
        x=normalized(point.x,size.width); y=normalized(point.y,size.height)
    }
    func pixelRect(width:Int,height:Int) -> CGRect? {
        guard width > 0,height > 0,zoom.isFinite,x.isFinite,y.isFinite else { return nil }
        let pixels=max(1,Int(Double(min(width,height))/Self.clamp(zoom,1,4)))
        let left=Int((Double(width-pixels)*(Self.clamp(x,-1,1)+1)/2).rounded())
        let top=Int((Double(height-pixels)*(Self.clamp(y,-1,1)+1)/2).rounded())
        return CGRect(x:left,y:top,width:pixels,height:pixels)
    }
    mutating func drag(by delta:CGPoint,frameSide:CGFloat,imageSize:CGSize) {
        guard frameSide > 0,delta.x.isFinite,delta.y.isFinite else { return }
        let extent=side(imageSize),start=origin(imageSize,side:extent)
        setOrigin(CGPoint(x:start.x-delta.x/frameSide*extent,y:start.y-delta.y/frameSide*extent),
                  size:imageSize,side:extent)
    }
    mutating func pinch(scale:CGFloat,from previous:CGPoint,to current:CGPoint,frameSide:CGFloat,imageSize:CGSize) {
        guard frameSide > 0,scale.isFinite,scale > 0,previous.x.isFinite,previous.y.isFinite,
              current.x.isFinite,current.y.isFinite else { return }
        let oldSide=side(imageSize),start=origin(imageSize,side:oldSide)
        func fraction(_ value:CGFloat) -> Double { Self.clamp(Double(value/frameSide),0,1) }
        let anchor=CGPoint(x:start.x+fraction(previous.x)*oldSide,y:start.y+fraction(previous.y)*oldSide)
        zoom=Self.clamp(zoom*Double(scale),1,4)
        let newSide=side(imageSize)
        setOrigin(CGPoint(x:anchor.x-fraction(current.x)*newSide,y:anchor.y-fraction(current.y)*newSide),
                  size:imageSize,side:newSide)
    }
}

/// Only the normalized square result belongs to this local library. The UUID
/// in the person record is safe to sync/backup independently of the image.
struct ManualDialogueUserImageStore {
    static let changed=Notification.Name("ManualDialogueUserImagesChanged")
    struct Finished {
        let image: UIImage
        let data: Data
        let ext: String
    }
    struct Crop:Equatable {
        let data:Data,ext:String,pixels:Int,digest:String
    }
    struct SyncEntry:Codable,Equatable {
        let account:String?,digest:String?
        var deleted:Bool
    }
    private struct SyncLedger:Codable {var version=1;var entries:[UUID:SyncEntry]=[:];var lastAccount:String?}
    enum Failure: Error { case invalidImage, tooLarge, storage, inUse, referencesChanged, deletionPending }
    struct Reference:Equatable,Identifiable {
        let id:String,novelID:String,novelTitle:String,personName:String
        var label:String { novelTitle + " / " + personName }
    }
    static let shared:Self = {
        var name="DialogueUserImages"
        #if DEBUG && targetEnvironment(simulator)
        if ManualDialogueUITestFixture.enabled && ProcessInfo.processInfo.arguments.contains("-ManualDialogueImageManagementFixture") {
            name="DialogueUserImagesUITest"
        }
        #endif
        return Self(directory:FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent(name,isDirectory:true))
    }()
    let directory: URL
    private let fm = FileManager.default
    private let thumbnailCache = NSCache<NSUUID, UIImage>()
    init(directory: URL) { self.directory = directory }

    static func loadSource(_ url: URL) throws -> UIImage {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0 else { throw Failure.invalidImage }
        guard bytes <= 100 * 1024 * 1024 else { throw Failure.tooLarge }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to:.image) == true,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { throw Failure.invalidImage }
        // Keep even non-streaming decoders within a bounded source size;
        // ordinary phone photos (including 48MP) remain supported.
        guard width.doubleValue * height.doubleValue <= 64_000_000 else { throw Failure.tooLarge }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw Failure.invalidImage }
        return UIImage(cgImage: cg)
    }

    static func loadExternalFile(_ url:URL) throws -> UIImage {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<UIImage,Error>?
        NSFileCoordinator(filePresenter:nil).coordinate(readingItemAt:url,options:.withoutChanges,error:&coordinationError) { coordinatedURL in
            result = Result { try loadSource(coordinatedURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw Failure.invalidImage }
        return try result.get()
    }

    static func crop(_ image: UIImage, zoom: Double, x: Double, y: Double) -> UIImage? {
        crop(image,state:.init(zoom:zoom,x:x,y:y))
    }
    static func crop(_ image:UIImage,state:ManualDialogueCropState) -> UIImage? {
        guard let cg=image.cgImage,let rect=state.pixelRect(width:cg.width,height:cg.height),
              let cropped=cg.cropping(to:rect) else { return nil }
        let output=min(rect.width,512)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: output,height: output),format:format).image { _ in
            UIImage(cgImage:cropped).draw(in:CGRect(x:0,y:0,width:output,height:output))
        }
    }

    static func finish(_ image: UIImage) throws -> Finished {
        guard let cg = image.cgImage, cg.width == cg.height, cg.width > 0, cg.width <= 512,
              let ctx = CGContext(data:nil,width:cg.width,height:cg.height,bitsPerComponent:8,bytesPerRow:cg.width*4,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let buffer = ctx.data else { throw Failure.invalidImage }
        ctx.draw(cg,in:CGRect(x:0,y:0,width:cg.width,height:cg.height))
        let pixels = buffer.assumingMemoryBound(to:UInt8.self)
        let transparent = (0..<(cg.width*cg.height)).contains { pixels[$0*4+3] < 255 }
        guard let data = transparent ? image.pngData() : image.jpegData(compressionQuality:0.9) else { throw Failure.invalidImage }
        return .init(image:image,data:data,ext:transparent ? "png" : "jpg")
    }

    // A transfer must contain the already-normalized crop, never an original.
    // This validation is independent of CloudKit/account selection; it does not
    // itself initiate a download, upload or persistent write.
    static let maximumTransferBytes=2*1024*1024
    static func validatedTransfer(_ data:Data,ext:String,pixels:Int,digest:String)throws->UIImage {
        guard !data.isEmpty,data.count<=maximumTransferBytes else{throw Failure.tooLarge}
        guard (1...512).contains(pixels),["jpg","png"].contains(ext),digest==SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined(),
              let source=CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetCount(source)==1,CGImageSourceGetStatus(source) == .statusComplete,
              let type=CGImageSourceGetType(source),type as String == (ext=="png" ? UTType.png.identifier:UTType.jpeg.identifier),
              let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue==pixels,
              (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue==pixels,
              ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) == 1,
              properties[kCGImagePropertyGPSDictionary]==nil,
              let cg=CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),cg.width==pixels,cg.height==pixels else{throw Failure.invalidImage}
        return UIImage(cgImage:cg)
    }

    /// The transport must supply a live authorization check covering the
    /// account, generation and tombstone ledger. Use on the serialized local
    /// library writer only. No network operation takes place here.
    func installTransfer(id:UUID,data:Data,ext:String,pixels:Int,digest:String,permitted:()->Bool)throws {
        guard permitted(),try syncEntries()[id]?.deleted != true else{throw Failure.storage}
        let checked=try Self.validatedTransfer(data,ext:ext,pixels:pixels,digest:digest)
        guard permitted() else{throw Failure.storage}
        let existing=["png","jpg"].map{path(id,$0)}.filter{fm.fileExists(atPath:$0.path)}
        if !existing.isEmpty {
            guard existing.count==1,let file=existing.first,file.pathExtension==ext,
                  (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize)==data.count,
                  try Data(contentsOf:file)==data else{throw Failure.storage}
            return // immutable same UUID, no rewrite or reorder
        }
        guard commit(.init(image:checked,data:data,ext:ext),id:id,savePerson:permitted) else{throw Failure.storage}
    }

    private func path(_ id: UUID, _ ext: String) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension(ext)
    }
    private var syncLedgerFile:URL {directory.appendingPathComponent("cloud-ledger-v1.json")}
    private func syncLedger()throws->SyncLedger {
        guard fm.fileExists(atPath:syncLedgerFile.path) else{return .init()}
        let file=try syncLedgerFile.resourceValues(forKeys:[.fileSizeKey]);guard (file.fileSize ?? Int.max)<=8*1024*1024 else{throw Failure.storage}
        let value=try JSONDecoder().decode(SyncLedger.self,from:Data(contentsOf:syncLedgerFile));guard value.version==1 else{throw Failure.storage};return value
    }
    func syncEntries()throws->[UUID:SyncEntry] {try syncLedger().entries}
    private func saveSyncEntries(_ entries:[UUID:SyncEntry])throws {
        var ledger=try syncLedger();ledger.entries=entries;try saveSyncLedger(ledger)
    }
    private func saveSyncLedger(_ ledger:SyncLedger)throws {
        let data=try JSONEncoder().encode(ledger);guard data.count<=8*1024*1024 else{throw Failure.storage}
        try fm.createDirectory(at:directory,withIntermediateDirectories:true);var dir=directory;var flags=URLResourceValues();flags.isExcludedFromBackup=true;try dir.setResourceValues(flags)
        try data.write(to:syncLedgerFile,options:.atomic)
    }
    /// Before adopting a newly verified account, quarantine any existing
    /// unbound crops to the previous account. This includes files created
    /// offline before the account change; they must never be sent to a new one.
    func prepareAccount(_ account:String)throws {
        var ledger=try syncLedger(),changed=ledger.lastAccount != account
        for id in ids() where ledger.entries[id]?.account==nil {
            let prior=ledger.lastAccount ?? account
            let digest=(try? localCrop(id))?.digest
            ledger.entries[id] = .init(account:prior,digest:digest,deleted:false);changed=true
        }
        if changed{ledger.lastAccount=account;try saveSyncLedger(ledger)}
    }
    func bind(_ id:UUID,account:String,digest:String)throws {
        var entries=try syncEntries()
        if let old=entries[id] {guard !old.deleted,old.account==nil || old.account==account,old.digest==nil || old.digest==digest else{throw Failure.storage}}
        let entry=SyncEntry(account:account,digest:digest,deleted:false);if entries[id] != entry {entries[id]=entry;try saveSyncEntries(entries)}
    }
    private func rememberDeletion(_ id:UUID,account:String?=nil)throws {
        var entries=try syncEntries();let old=entries[id]
        if let bound=old?.account,let account,bound != account{throw Failure.storage}
        let tombstone=SyncEntry(account:old?.account ?? account,digest:old?.digest,deleted:true)
        if entries[id] != tombstone{entries[id]=tombstone;try saveSyncEntries(entries)}
    }
    func cleanupDeleted(_ id:UUID,reserved:Bool)throws {
        guard try syncEntries()[id]?.deleted==true,!reserved else{return}
        for ext in ["png","jpg"] {let file=path(id,ext);if fm.fileExists(atPath:file.path){try fm.removeItem(at:file)}}
        thumbnailCache.removeObject(forKey:id as NSUUID)
    }
    func receiveDeletion(_ id:UUID,account:String,reserved:Bool)throws {
        let previous=try syncEntries()[id];try rememberDeletion(id,account:account)
        // Durable tombstone first: a crash/failed unlink cannot resurrect the image.
        try? cleanupDeleted(id,reserved:reserved)
        if previous?.deleted != true{DispatchQueue.main.async{NotificationCenter.default.post(name:Self.changed,object:nil)}}
    }
    func localCrop(_ id:UUID)throws->Crop? {
        guard try syncEntries()[id]?.deleted != true else{return nil}
        let files=["png","jpg"].map{path(id,$0)}.filter{fm.fileExists(atPath:$0.path)}
        guard !files.isEmpty else{return nil};guard files.count==1,let file=files.first,let bytes=try file.resourceValues(forKeys:[.fileSizeKey]).fileSize,bytes>0,bytes<=Self.maximumTransferBytes else{throw Failure.invalidImage}
        let data=try Data(contentsOf:file),digest=SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
        guard let source=CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],let pixels=(props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue else{throw Failure.invalidImage}
        _=try Self.validatedTransfer(data,ext:file.pathExtension,pixels:pixels,digest:digest)
        return .init(data:data,ext:file.pathExtension,pixels:pixels,digest:digest)
    }
    private var orderFile:URL {directory.appendingPathComponent("order.json")}
    func ids() -> [UUID] {
        let files = (try? fm.contentsOfDirectory(at:directory,includingPropertiesForKeys:[.creationDateKey,.isRegularFileKey])) ?? []
        var dates:[UUID:Date]=[:]
        for url in files {
            guard ["png","jpg"].contains(url.pathExtension),let id=UUID(uuidString:url.deletingPathExtension().lastPathComponent),let values=try? url.resourceValues(forKeys:[.creationDateKey,.isRegularFileKey]),values.isRegularFile==true else{continue}
            let date=values.creationDate ?? .distantPast
            dates[id]=min(dates[id] ?? date,date)
        }
        if let entries=try? syncEntries(){for (id,entry) in entries where entry.deleted{dates.removeValue(forKey:id)}}
        let stored=(try? JSONDecoder().decode([UUID].self,from:Data(contentsOf:orderFile))) ?? []
        var seen=Set<UUID>();let existing=stored.filter{dates[$0] != nil && seen.insert($0).inserted}
        return existing+dates.keys.filter{!seen.contains($0)}.sorted{dates[$0]==dates[$1] ? $0.uuidString<$1.uuidString : dates[$0]!<dates[$1]!}
    }
    private func persistOrder(_ ids:[UUID])throws {
        try JSONEncoder().encode(ids).write(to:orderFile,options:.atomic)
    }
    func reorder(_ ids:[UUID])throws {
        let current=self.ids();guard ids.count==current.count,Set(ids)==Set(current) else{throw Failure.storage}
        try persistOrder(ids)
    }
    func image(_ id: UUID) -> UIImage? {
        if (try? syncEntries()[id]?.deleted)==true{return nil}
        for ext in ["png","jpg"] {
            let url = path(id,ext)
            guard fm.fileExists(atPath:url.path) else { continue }
            if let cached = thumbnailCache.object(forKey:id as NSUUID) { return cached }
            if let result = try? Self.loadSource(url), let cg = result.cgImage, cg.width == cg.height, cg.width <= 512 {
                thumbnailCache.countLimit = 48
                thumbnailCache.setObject(result,forKey:id as NSUUID)
                return result
            }
        }
        thumbnailCache.removeObject(forKey:id as NSUUID)
        return nil
    }
    static func references(realm:Realm) -> [UUID:[Reference]] {
        var result:[UUID:[Reference]]=[:]
        for person in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false") {
            // Protect a recorded reference even if an unrelated style field
            // cannot be decoded by the current renderer.
            guard let object = try? JSONSerialization.jsonObject(with:Data(person.avatarStyleJSON.utf8)) as? [String:Any],
                  let raw=object["userImageID"] as? String,let id=UUID(uuidString:raw) else { continue }
            let title=RealmNovel.SearchNovelWith(realm:realm,novelID:person.novelID)?.title ?? NSLocalizedString("Dialogue_AvatarUnknownNovel",value:"Unknown novel",comment:"")
            result[id,default:[]].append(.init(id:person.id,novelID:person.novelID,novelTitle:title,personName:person.name))
        }
        return result.mapValues{$0.sorted{$0.novelID==$1.novelID ? $0.id<$1.id : $0.novelID<$1.novelID}}
    }
    static func usageCounts(realm:Realm) -> [UUID:Int] { references(realm:realm).mapValues(\.count) }
    /// Recheck use at the point of deletion; the caller owns the current
    /// Realm transaction and supplies the live editor reservation check.
    func removeUnused(_ id:UUID,usage:() throws -> Int,reserved:()->Bool) throws {
        guard try usage() == 0,!reserved() else { throw Failure.inUse }
        try removeFile(id)
    }
    // File deletion leaves the reference intact: the renderer uses a stable
    // fallback with the saved colors/shape. Thus even a failed or interrupted
    // filesystem operation cannot partly rewrite character records.
    func removeConfirmed(_ id:UUID,confirmed:[Reference],current:()throws->[Reference],reserved:()->Bool)throws {
        guard !reserved() else{throw Failure.inUse}
        guard try current()==confirmed else{throw Failure.referencesChanged}
        try removeFile(id)
    }
    private func removeFile(_ id:UUID)throws {
        let files=["png","jpg"].map{path(id,$0)}.filter{fm.fileExists(atPath:$0.path)}
        guard files.count==1,let file=files.first else { throw Failure.storage }
        try rememberDeletion(id)
        // A successful durable deletion intent is authoritative even if the
        // physical unlink must be retried. The image is no longer selectable.
        defer{thumbnailCache.removeObject(forKey:id as NSUUID);DispatchQueue.main.async { NotificationCenter.default.post(name:Self.changed,object:nil) }}
        do{try fm.removeItem(at:file)}catch{throw Failure.deletionPending}
    }
    // The person write is the commit boundary. A failed write must remove a
    // new image, but never touch a reusable image already in the library.
    func commit(_ finished: Finished, id: UUID, savePerson: () -> Bool) -> Bool {
        guard ["png","jpg"].contains(finished.ext) else { return false }
        guard let entries=try? syncEntries(),entries[id]?.deleted != true else{return false}
        let target = path(id,finished.ext)
        guard !fm.fileExists(atPath:path(id,"png").path), !fm.fileExists(atPath:path(id,"jpg").path) else { return false }
        let previous=ids()
        do {
            try fm.createDirectory(at:directory,withIntermediateDirectories:true)
            var dir = directory
            var flags = URLResourceValues(); flags.isExcludedFromBackup = true
            try dir.setResourceValues(flags)
            try finished.data.write(to:target,options:.atomic)
            var file = target; try file.setResourceValues(flags)
            try persistOrder(previous+[id])
            if savePerson() { DispatchQueue.main.async {NotificationCenter.default.post(name:Self.changed,object:nil)};return true }
        } catch {}
        thumbnailCache.removeObject(forKey:id as NSUUID)
        try? fm.removeItem(at:target)
        try? persistOrder(previous)
        return false
    }
}

/// Transport-independent reconciliation rules for the final-crop sync.
/// Account and generation come from a verified, active private CloudKit
/// session; cancelled/disabled sessions cannot plan a transfer. The caller
/// must check the same lease again before any asynchronous result is applied.
enum ManualDialogueUserImageSyncPolicy {
    struct Lease:Equatable {let account:String,generation:UUID}
    struct Local:Equatable {let account:String?,digest:String?,deleted:Bool}
    enum Remote:Equatable {case unavailable,missing,asset(String),tombstone}
    enum Action:Equatable {case none,bind,upload,download,writeTombstone,rememberTombstone,conflict}
    static func action(lease:Lease,current:Lease?,local:Local?,remote:Remote)->Action {
        guard current==lease,!lease.account.isEmpty,remote != .unavailable else{return .none}
        // Account-bound files/tombstones must never cross into another account.
        if let account=local?.account,account != lease.account{return .none}
        if case .tombstone=remote{return .rememberTombstone}
        if local?.deleted==true {
            // An unbound, never-synced local deletion has no remote scope.
            return local?.account==lease.account ? .writeTombstone : .none
        }
        switch remote {
        case .unavailable,.tombstone:return .none
        case .missing:return local?.digest != nil ? .upload : .none
        case .asset(let digest):
            guard let localDigest=local?.digest else{return .download}
            guard localDigest==digest else{return .conflict}
            return local?.account==nil ? .bind : .none
        }
    }
}

/// A dedicated record zone in the app's existing private container. Metadata
/// scans never consume IceCream's change token; missing payloads are retried
/// by stable UUID after every successful scan, including across restarts.
struct ManualDialogueCropCloudHeader:Equatable {
    let tag:String,deleted:Bool,digest:String?
}
@MainActor protocol ManualDialogueCropCloudTransport {
    func account()async throws->String
    func prepare(verify:()async throws->Void)async throws
    func catalog(verify:()async throws->Void)async throws->[UUID:ManualDialogueCropCloudHeader]
    func fetch(_ id:UUID,expected:ManualDialogueCropCloudHeader,verify:()async throws->Void)async throws->ManualDialogueUserImageStore.Crop
    func put(_ id:UUID,crop:ManualDialogueUserImageStore.Crop?,expected:ManualDialogueCropCloudHeader?,verify:()async throws->Void)async throws
}

@MainActor final class ManualDialogueCropCloudKit:ManualDialogueCropCloudTransport {
    private let container:CKContainer
    private var database:CKDatabase{container.privateCloudDatabase}
    private let zone=CKRecordZone.ID(zoneName:"ManualDialogueUserImagesV1",ownerName:CKCurrentUserDefaultName)
    private let type="ManualDialogueUserImageV1"
    private let metadata=["deleted","digest","ext","pixels","bytes"]
    init(container:CKContainer){self.container=container}
    func account()async throws->String {
        let identity=try await container.userRecordID()
        return SHA256.hash(data:Data(identity.recordName.utf8)).map{String(format:"%02x",$0)}.joined()
    }
    func prepare(verify:()async throws->Void)async throws {
        try await verify()
        do{_ = try await database.recordZone(for:zone)}catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            try await verify();_ = try await database.save(CKRecordZone(zoneID:zone))
        }
        try await verify()
    }
    private func id(_ record:CKRecord)throws->UUID {
        guard record.recordType==type,record.recordID.zoneID==zone,let id=UUID(uuidString:record.recordID.recordName),id.uuidString==record.recordID.recordName else{throw ManualDialogueUserImageStore.Failure.storage};return id
    }
    private func header(_ record:CKRecord)throws->ManualDialogueCropCloudHeader {
        _ = try id(record);guard let tag=record.recordChangeTag,let flag=record["deleted"] as? NSNumber,[0,1].contains(flag.intValue) else{throw ManualDialogueUserImageStore.Failure.storage}
        if flag.boolValue{return .init(tag:tag,deleted:true,digest:nil)}
        guard let digest=record["digest"] as? String,digest.count==64,digest.allSatisfy({"0123456789abcdef".contains($0)}),let ext=record["ext"] as? String,["jpg","png"].contains(ext),let pixels=record["pixels"] as? NSNumber,(1...512).contains(pixels.intValue),let bytes=record["bytes"] as? NSNumber,(1...ManualDialogueUserImageStore.maximumTransferBytes).contains(bytes.intValue) else{throw ManualDialogueUserImageStore.Failure.invalidImage}
        return .init(tag:tag,deleted:false,digest:digest)
    }
    func catalog(verify:()async throws->Void)async throws->[UUID:ManualDialogueCropCloudHeader] {
        var token:CKServerChangeToken?,result:[UUID:ManualDialogueCropCloudHeader]=[:],pages=0
        repeat {
            try await verify();let changes=try await database.recordZoneChanges(inZoneWith:zone,since:token,desiredKeys:metadata,resultsLimit:100);try await verify()
            for resultValue in changes.modificationResultsByID.values {let record=try resultValue.get().record;guard record.recordType==type else{continue};result[try id(record)]=try header(record)}
            for deletion in changes.deletions where deletion.recordType==type{if let id=UUID(uuidString:deletion.recordID.recordName){result.removeValue(forKey:id)}}
            token=changes.changeToken;pages+=1;if !changes.moreComing{return result}
            guard pages<1000 else{throw ManualDialogueUserImageStore.Failure.storage}
        }while true
    }
    private func recordID(_ id:UUID)->CKRecord.ID{.init(recordName:id.uuidString,zoneID:zone)}
    func fetch(_ id:UUID,expected:ManualDialogueCropCloudHeader,verify:()async throws->Void)async throws->ManualDialogueUserImageStore.Crop {
        try await verify();let record=try await database.record(for:recordID(id));try await verify()
        guard try header(record)==expected,!expected.deleted,let digest=expected.digest,let ext=record["ext"] as? String,let pixels=(record["pixels"] as? NSNumber)?.intValue,let bytes=(record["bytes"] as? NSNumber)?.intValue,let asset=record["image"] as? CKAsset,let url=asset.fileURL,try url.resourceValues(forKeys:[.fileSizeKey]).fileSize==bytes else{throw ManualDialogueUserImageStore.Failure.invalidImage}
        let data=try Data(contentsOf:url);guard data.count==bytes else{throw ManualDialogueUserImageStore.Failure.invalidImage};_ = try ManualDialogueUserImageStore.validatedTransfer(data,ext:ext,pixels:pixels,digest:digest)
        return .init(data:data,ext:ext,pixels:pixels,digest:digest)
    }
    func put(_ id:UUID,crop:ManualDialogueUserImageStore.Crop?,expected:ManualDialogueCropCloudHeader?,verify:()async throws->Void)async throws {
        let record:CKRecord
        if let expected {
            guard crop==nil,!expected.deleted else{throw ManualDialogueUserImageStore.Failure.storage}
            try await verify();record=try await database.record(for:recordID(id));try await verify();guard try header(record)==expected else{throw ManualDialogueUserImageStore.Failure.storage}
        }else{record=CKRecord(recordType:type,recordID:recordID(id))}
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:temp)}
        record["deleted"]=NSNumber(value:crop==nil)
        if let crop {
            _=try ManualDialogueUserImageStore.validatedTransfer(crop.data,ext:crop.ext,pixels:crop.pixels,digest:crop.digest)
            try crop.data.write(to:temp,options:.atomic)
            record["digest"]=crop.digest;record["ext"]=crop.ext;record["pixels"]=NSNumber(value:crop.pixels);record["bytes"]=NSNumber(value:crop.data.count);record["image"]=CKAsset(fileURL:temp)
        } else {for key in ["digest","ext","pixels","bytes","image"]{record[key]=nil}}
        try await verify();let response=try await database.modifyRecords(saving:[record],deleting:[],savePolicy:.ifServerRecordUnchanged,atomically:true)
        guard let saved=response.saveResults[record.recordID] else{throw ManualDialogueUserImageStore.Failure.storage};_ = try saved.get();try await verify()
    }
}

@MainActor final class ManualDialogueCropSync {
    private let store:ManualDialogueUserImageStore,transport:ManualDialogueCropCloudTransport
    private let enabled:()->Bool,references:()throws->Set<UUID>,reserved:(UUID)->Bool
    private var generation=UUID(),task:Task<Void,Never>?,retry:Task<Void,Never>?,pending=false
    init(store:ManualDialogueUserImageStore,transport:ManualDialogueCropCloudTransport,enabled:@escaping()->Bool,references:@escaping()throws->Set<UUID>,reserved:@escaping(UUID)->Bool={_ in false}){self.store=store;self.transport=transport;self.enabled=enabled;self.references=references;self.reserved=reserved}
    func invalidate(){generation=UUID();task?.cancel();retry?.cancel();retry=nil;pending=false}
    func request(){
        guard enabled() else{invalidate();return};pending=true;retry?.cancel();retry=nil;guard task==nil else{return}
        task=Task{@MainActor [weak self] in
            guard let self else{return}
            while pending && enabled(){pending=false;do{try await syncOnce()}catch{if !Task.isCancelled,enabled(){scheduleRetry()}};if Task.isCancelled{break}}
            task=nil;if pending && enabled(){request()}
        }
    }
    private func scheduleRetry(){guard retry==nil else{return};retry=Task{@MainActor [weak self] in try? await Task.sleep(nanoseconds:60_000_000_000);guard !Task.isCancelled else{return};self?.retry=nil;self?.request()}}
    func syncOnce()async throws {
        guard enabled(),!Task.isCancelled else{return}
        let epoch=generation,account=try await transport.account(),lease=ManualDialogueUserImageSyncPolicy.Lease(account:account,generation:epoch)
        func permitted()->Bool{enabled() && generation==epoch && !Task.isCancelled}
        func verify()async throws {guard permitted() else{throw CancellationError()};guard try await transport.account()==account,permitted() else{throw CancellationError()}}
        try await verify();try store.prepareAccount(account);try await transport.prepare(verify:verify)
        let remote=try await transport.catalog(verify:verify),refs=try references(),saved=try store.syncEntries()
        let candidates=Set(store.ids()).union(saved.keys).union(remote.keys).union(refs)
        var needsRetry=false
        for id in candidates.sorted(by:{$0.uuidString<$1.uuidString}) {
            await Task.yield()
            guard permitted() else{throw CancellationError()}
            do {
                let entry=try store.syncEntries()[id]
                if let bound=entry?.account,bound != account{continue}
                if entry?.deleted==true{try? store.cleanupDeleted(id,reserved:reserved(id))}
                let crop=try store.localCrop(id)
                if let known=entry?.digest,let crop,known != crop.digest{throw ManualDialogueUserImageStore.Failure.storage}
                let local:ManualDialogueUserImageSyncPolicy.Local?=(entry != nil || crop != nil) ? .init(account:entry?.account,digest:crop?.digest,deleted:entry?.deleted==true):nil
                let header=remote[id],remoteState:ManualDialogueUserImageSyncPolicy.Remote
                if let header {if header.deleted{remoteState = .tombstone}else if let digest=header.digest{remoteState = .asset(digest)}else{throw ManualDialogueUserImageStore.Failure.invalidImage}}else{remoteState = .missing}
                let action=ManualDialogueUserImageSyncPolicy.action(lease:lease,current:permitted() ? lease:nil,local:local,remote:remoteState)
                switch action {
                case .none: if refs.contains(id),crop==nil,entry?.deleted != true,header==nil{needsRetry=true}
                case .conflict:needsRetry=true
                case .bind:try await verify();if let digest=crop?.digest{try store.bind(id,account:account,digest:digest)}
                case .upload:
                    guard let crop else{throw ManualDialogueUserImageStore.Failure.storage};try await verify();try store.bind(id,account:account,digest:crop.digest)
                    try await transport.put(id,crop:crop,expected:header,verify:{try await verify();guard try self.store.syncEntries()[id]?.deleted != true else{throw ManualDialogueUserImageStore.Failure.storage}})
                case .download:
                    guard let header else{throw ManualDialogueUserImageStore.Failure.storage};let received=try await transport.fetch(id,expected:header,verify:verify);try await verify()
                    guard received.digest==header.digest else{throw ManualDialogueUserImageStore.Failure.invalidImage};_ = try ManualDialogueUserImageStore.validatedTransfer(received.data,ext:received.ext,pixels:received.pixels,digest:received.digest)
                    try store.bind(id,account:account,digest:received.digest)
                    try store.installTransfer(id:id,data:received.data,ext:received.ext,pixels:received.pixels,digest:received.digest,permitted:{permitted()})
                case .writeTombstone:try await transport.put(id,crop:nil,expected:header,verify:verify)
                case .rememberTombstone:try await verify();try store.receiveDeletion(id,account:account,reserved:reserved(id))
                }
            }catch {guard permitted() else{throw CancellationError()};needsRetry=true}
        }
        if needsRetry{throw ManualDialogueUserImageStore.Failure.storage}
    }
}

/// All avatar editors share this local reservation list. An uncommitted
/// selection must not become deletable merely because its Realm row has not
/// been saved yet (including another open scene).
final class ManualDialogueAvatarImageReservations:ObservableObject {
    static let shared=ManualDialogueAvatarImageReservations()
    static let changed=Notification.Name("ManualDialogueAvatarReservationsChanged")
    @Published private(set) var selections:[UUID:UUID]=[:]
    func select(token:UUID,id:UUID?) {
        if selections[token] != id { selections[token]=id;NotificationCenter.default.post(name:Self.changed,object:nil) }
    }
    func contains(_ id:UUID)->Bool { selections.values.contains(id) }
}

/// Observe only the actually selected Cloud Realm, not the preflight
/// IceCream engine. All image-ledger and image-file mutations are serialized
/// on the main actor alongside the existing avatar editor.
@MainActor final class ManualDialogueCropSyncBridge {
    static let shared=ManualDialogueCropSyncBridge()
    private let sync:ManualDialogueCropSync
    private var token:NotificationToken?,observers:[NSObjectProtocol]=[]
    private var lastReferences=Set<UUID>()
    private static var enabled:Bool {RealmUtil.IsUseCloudRealm() && !ManualDialogueUITestFixture.enabled}
    private init(){
        sync=ManualDialogueCropSync(store:.shared,transport:ManualDialogueCropCloudKit(container:RealmUtil.GetContainer()),enabled:{Self.enabled},references:{guard Self.enabled else{throw CancellationError()};return Set(ManualDialogueUserImageStore.references(realm:try RealmUtil.GetCloudRealm()).keys)},reserved:{ManualDialogueAvatarImageReservations.shared.contains($0)})
        let center=NotificationCenter.default
        observers.append(center.addObserver(forName:.CKAccountChanged,object:nil,queue:.main){[weak self] _ in Task{@MainActor in self?.accountChanged()}})
        observers.append(center.addObserver(forName:ManualDialogueUserImageStore.changed,object:nil,queue:.main){[weak self] _ in Task{@MainActor in self?.request()}})
        observers.append(center.addObserver(forName:ManualDialogueAvatarImageReservations.changed,object:nil,queue:.main){[weak self] _ in Task{@MainActor in self?.cleanup()}})
    }
    private func accountChanged(){sync.invalidate();token?.invalidate();token=nil;request()}
    func settingChanged(){sync.invalidate();token?.invalidate();token=nil;request()}
    private func cleanup(){let store=ManualDialogueUserImageStore.shared;if let entries=try? store.syncEntries(){for (id,entry) in entries where entry.deleted {try? store.cleanupDeleted(id,reserved:ManualDialogueAvatarImageReservations.shared.contains(id))}}}
    func request(){
        cleanup()
        guard Self.enabled else{sync.invalidate();token?.invalidate();token=nil;return}
        if token==nil,let realm=try? RealmUtil.GetCloudRealm(){
            lastReferences=Set(ManualDialogueUserImageStore.references(realm:realm).keys)
            token=realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").observe{[weak self] change in
                if case .update=change{Task{@MainActor in guard let self,Self.enabled,let current=try? RealmUtil.GetCloudRealm() else{return};let refs=Set(ManualDialogueUserImageStore.references(realm:current).keys);if refs != self.lastReferences{self.lastReferences=refs;self.sync.request()}}}
            }
        }
        sync.request()
    }
}

private final class ManualDialogueAvatarEditLease:ObservableObject {
    let token=UUID()
    func select(_ id:UUID?) { ManualDialogueAvatarImageReservations.shared.select(token:token,id:id) }
    deinit {
        let token=self.token
        if Thread.isMainThread { ManualDialogueAvatarImageReservations.shared.select(token:token,id:nil) }
        else { DispatchQueue.main.async { ManualDialogueAvatarImageReservations.shared.select(token:token,id:nil) } }
    }
}

enum ManualDialogueAvatar {
    enum Category: String, Codable, CaseIterable, Hashable {
        case userImages = "user"
        case feminine = "female"
        case masculine = "male"
        case other
        var title: String {
            switch self {
            case .userImages: return NSLocalizedString("Dialogue_AvatarUserImages", value: "User images", comment: "")
            case .feminine: return NSLocalizedString("Dialogue_AvatarFeminine", value: "Feminine", comment: "")
            case .masculine: return NSLocalizedString("Dialogue_AvatarMasculine", value: "Masculine", comment: "")
            case .other: return NSLocalizedString("Dialogue_AvatarOther", value: "Other", comment: "")
            }
        }
        var artworks: [Int] {
            let ids = ManualDialogueAvatar.catalogData.items.filter { $0.group == self && $0.status == .active }.map(\.id)
            return ManualDialogueAvatar.orderedArtworks(ids, preferred: ManualDialogueAvatar.catalogData.pickerOrderByGroup?[rawValue] ?? []) + (self == .other ? [ManualDialogueAvatar.unknownArtwork] : [])
        }
    }
    // A profile applies only to the voice it describes. Explicit unknown or
    // neutral impressions must not be replaced by guesses from a name.
    static func initialArtworkCategory(speaker: RealmSpeakerSetting?, realm: Realm) -> Category? {
        guard let speaker, !speaker.isDeleted else { return nil }
        func category(_ raw: String) -> Category? {
            switch SpeakerGenderImpression(rawValue: raw) {
            case .masculine: return .masculine
            case .feminine: return .feminine
            default: return nil
            }
        }
        let profile = SpeakerAIProfile(speaker)
        guard !SpeakerAIProfile.needsReview(speaker) else { return nil }
        if !speaker.aiGenderImpression.isEmpty { return category(profile.gender) }
        if speaker.type == "IRODORI" { return category(SpeakerAIProfile.source(speaker,realm:realm).gender) }
        if speaker.type == "AVSpeechSynthesizer", !speaker.voiceIdentifier.isEmpty,
           let voice = SystemVoiceSelection.exactVoice(identifier:speaker.voiceIdentifier) {
            switch voice.gender {
            case .male: return .masculine
            case .female: return .feminine
            default: return nil
            }
        }
        return nil
    }
    private enum Availability: String, Codable { case active }
    private struct Artwork: Codable {
        let id: Int
        let nameJA: String
        let group: Category
        let status: Availability
        let full: Bool
        let outer: Bool
        let inner: Bool
        let separator: Bool
        let innerMode: String?
        // Presence selects the tonal portrait renderer; false denotes artwork
        // without skin (e.g. a robot). Older silhouettes use the existing masks.
        let portraitSkin: Bool?
        let originalColor: Bool?
    }
    private struct Catalogue: Codable {
        let version: Int
        let separatorOpacity: CGFloat
        let items: [Artwork]
        let pickerOrderByGroup: [String: [Int]]?
    }
    private static let catalogData: Catalogue = {
        if let data = NSDataAsset(name: "DialogueAvatarCatalogue")?.data,
           let value = try? JSONDecoder().decode(Catalogue.self, from: data),
           Set(value.items.map(\.id)).count == value.items.count,
           value.items.contains(where: { $0.status == .active }),
           (0...1).contains(value.separatorOpacity) {
            return value
        }
        // A missing or invalid catalogue must still allow safe default rendering.
        let defaults: [(Int, Category)] = [(27, .feminine), (36, .feminine), (40, .masculine), (65, .masculine), (43, .feminine)]
        return .init(version: 0, separatorOpacity: 0.52, items: defaults.map {
            Artwork(id: $0.0, nameJA: "", group: $0.1, status: .active, full: true, outer: false, inner: false, separator: false, innerMode: nil, portraitSkin: nil, originalColor: nil)
        }, pickerOrderByGroup: nil)
    }()
    private static let artworkByID = Dictionary(uniqueKeysWithValues: catalogData.items.map { ($0.id, $0) })
    static let unknownArtwork=123
    static let catalogue = catalogData.items.map(\.id)+[unknownArtwork]
    static var catalogueVersion: Int { catalogData.version }
    // This is solely the picker order. Unknown, duplicated, inactive or
    // differently grouped IDs cannot be made selectable by an order table.
    // Newly added entries absent from the table have a stable ID-order tail.
    static func orderedArtworks(_ ids: [Int], preferred: [Int]) -> [Int] {
        var remaining = Set(ids)
        var result: [Int] = []
        for id in preferred where remaining.remove(id) != nil { result.append(id) }
        return result + remaining.sorted()
    }
    private static let activeArtworks = catalogData.items.filter { $0.status == .active }.map(\.id)
    static func isSelectable(_ artwork: Int) -> Bool { artwork==unknownArtwork || artworkByID[artwork]?.status == .active }
    static func aiCandidates(bundle:Bundle = .main)->[[String:Any]] {
        catalogData.items.filter{$0.status == .active}.sorted{$0.id<$1.id}.map{["id":$0.id,"name":NSLocalizedString(String(format:"Dialogue_ArtworkName%02d",$0.id),bundle:bundle,value:$0.nameJA,comment:"")]}
    }
    static func recommendedArtwork(_ id:Int?)->Int? {guard let id,artworkByID[id]?.status == .active else{return nil};return id}
    static func recommendedStyle(artwork:Int?,voice:SpeakerAICandidate?,identity:String,occupied:[ManualDialogueAvatarStyle])->ManualDialogueAvatarStyle {
        let gender=voice.flatMap{$0.profile.gender.isEmpty ? $0.fallbackAvatarGender:$0.profile.gender}
        let group:Category?=gender == "masculine" ? .masculine : gender == "feminine" ? .feminine : nil
        let seed=Int(UInt32(AIAnalysisSnapshot.digest(identity).prefix(8),radix:16) ?? 0)
        let groupArt=group?.artworks ?? []
        let id=recommendedArtwork(artwork) ?? (groupArt.isEmpty ? unknownArtwork : groupArt[seed % groupArt.count])
        let backgrounds=[0xFFFFFF,0xE5F0FA,0xF8E5E0,0xE6F3E6,0xF1E6F8,0xFFF2CD,0xE0F3F1,0xF0E7DE]
        let borders:[Int?]=[nil,0x4361AE,0xA55D52,0x487852,0x7956A4,0x8D6B35]
        let used=occupied.filter{$0.userImageID==nil && $0.artwork==id}
        let choices=backgrounds.flatMap{bg in ManualDialogueAvatarStyle.Shape.allCases.flatMap{shape in borders.map{border in ManualDialogueAvatarStyle(artwork:id,shape:shape,background:bg,face:artworkByID[id]?.portraitSkin==true ? 0xF4C7AA:0xFFFFFF,border:border)}}}
        func score(_ style:ManualDialogueAvatarStyle)->Int{used.reduce(0){$0+($1.background==style.background ? 4:0)+($1.shape==style.shape ? 2:0)+($1.border==style.border ? 2:0)+($1.background==style.background && $1.shape==style.shape && $1.border==style.border ? 100:0)}}
        let ordered=Array(choices.dropFirst(seed % choices.count))+Array(choices.prefix(seed % choices.count))
        return ordered.min{score($0)<score($1)} ?? .init(artwork:id)
    }
    // Stable choices independent of picker ordering or additions.
    private static let defaultArtworks = [27, 36, 40, 65, 43]
    private static let cache = NSCache<NSString, UIImage>()

    static func initial(personID: String) -> ManualDialogueAvatarStyle {
        let seed = UInt32(AIAnalysisSnapshot.digest(personID).prefix(8), radix: 16) ?? 0
        let preferred = defaultArtworks.filter(isSelectable)
        let defaults = preferred.isEmpty ? activeArtworks : preferred
        let id = defaults[Int(seed) % defaults.count]
        // New unedited tonal portraits have an actual skin region, rather
        // than a cutout. Preserve existing saved colors (including white).
        return .init(artwork: id, face: artworkByID[id]?.portraitSkin == true ? 0xF4C7AA : 0xFFFFFF)
    }
    static func usesOriginalColors(_ artwork: Int) -> Bool { artworkByID[artwork]?.originalColor == true }
    static func hasFaceMask(_ artwork: Int) -> Bool {
        if let skin = artworkByID[artwork]?.portraitSkin {
            return skin && UIImage(named: assetName(artwork) + "PortraitMask") != nil
        }
        return !innerMasks(assetName(artwork)).isEmpty
    }
    static func hasOptionalFaceMask(_ artwork: Int) -> Bool {
        artworkByID[artwork]?.innerMode == "optionalCutoutUnderlay" && hasFaceMask(artwork)
    }
    static func hasSeparator(_ artwork: Int) -> Bool {
        artworkByID[artwork]?.separator == true && UIImage(named: assetName(artwork) + "Separator") != nil
    }
    private static func assetName(_ artwork: Int) -> String { String(format: "DialogueAvatar%02d", artwork) }
    static func accessibilityName(_ artwork: Int) -> String {
        if artwork==unknownArtwork{return NSLocalizedString("Dialogue_AvatarUnknown",value:"Unknown",comment:"")}
        let fallback = artworkByID[artwork]?.nameJA ?? ""
        let description = NSLocalizedString(String(format: "Dialogue_ArtworkName%02d", artwork), value: fallback, comment: "")
        if description.isEmpty { return String(format: NSLocalizedString("Dialogue_AvatarArtwork", value: "Silhouette %d", comment: ""), artwork) }
        return String(format: NSLocalizedString("Dialogue_ArtworkDescription", value: "%@, artwork %d", comment: ""), description, artwork)
    }
    private static func innerMasks(_ name: String) -> [UIImage] {
        if let inner = UIImage(named: name + "Inner") { return [inner] }
        return ["Face", "Neck"].compactMap { UIImage(named: name + $0) }
    }

    // Packed mask channels (straight RGBA): skin coverage, skin shadow,
    // inner-ear proportion, and the original source alpha. The source retains
    // silhouette geometry and neutral details (e.g. a white inner collar).
    // An optional material mask selects shared-hue hair and outer garments.
    // Untinted details keep their source color, while skin stays independently
    // recolorable. Portraits without this mask use the existing tonal mapping.
    static func tonalPortrait(full: UIImage, mask: UIImage, tintMask: UIImage? = nil, ink: Int, face: Int) -> UIImage? {
        let size = 144
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        func pixels(_ image: UIImage) -> [UInt8]? {
            guard let cg = image.cgImage,
                  let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: space, bitmapInfo: info.rawValue),
                  let data = ctx.data else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: size * size * 4))
        }
        guard var source = pixels(full), let material = pixels(mask) else { return nil }
        let tint = tintMask.flatMap(pixels)
        let inkChannels = (0..<3).map { Double((ink >> (16 - $0 * 8)) & 255) }
        let faceChannels = (0..<3).map { Double((face >> (16 - $0 * 8)) & 255) }
        let peak = (inkChannels.max() ?? 0) / 255
        let hue = peak > 0 ? inkChannels.map { $0 / (255 * peak) } : [1.0, 1.0, 1.0]
        let floor = min(0.75, peak)
        for i in stride(from: 0, to: source.count, by: 4) {
            let alpha = Double(source[i+3])
            guard alpha > 0 else { continue }
            let maskAlpha = max(1, Double(material[i+3]))
            let skin = min(1, Double(material[i])/maskAlpha)
            let shadow = min(0.47, Double(material[i+1])/maskAlpha)
            let ear = min(1, Double(material[i+2])/maskAlpha)
            let luminance = min(1, (0.2126 * Double(source[i]) + 0.7152 * Double(source[i+1]) + 0.0722 * Double(source[i+2])) / alpha)
            let shade = 1 - shadow * (1-ear) - 0.22 * ear
            let tintCoverage = min(1, Double(tint?[i+3] ?? 0) / alpha)
            let value = floor + (0.975-floor) * luminance
            for c in 0..<3 {
                let outer: Double
                if tint != nil {
                    // Constant hue/saturation with a luminance-driven value
                    // retains the difference between silver hair and dark cloth.
                    let original = Double(source[i+c]) * 255 / alpha
                    outer = original * (1-tintCoverage) + 255 * hue[c] * value * tintCoverage
                } else {
                    outer = inkChannels[c] * (1-luminance) + 255 * luminance
                }
                let inner = faceChannels[c] * shade
                source[i+c] = UInt8(max(0, min(alpha, ((outer * (1-skin) + inner * skin) * alpha / 255).rounded())))
            }
        }
        guard let provider = CGDataProvider(data: Data(source) as CFData),
              let cg = CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32,
                               bytesPerRow: size * 4, space: space, bitmapInfo: info, provider: provider,
                               decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg, scale: 3, orientation: .up)
    }

    static func image(personID: String, style: ManualDialogueAvatarStyle?, draftImage: UIImage? = nil) -> UIImage? {
        let value = style ?? initial(personID: personID)
        if let id = value.userImageID {
            guard let userImage = draftImage ?? ManualDialogueUserImageStore.shared.image(id) else {
                var fallback=value;fallback.userImageID=nil;fallback.eyewear=nil;fallback.artwork=initial(personID:personID).artwork
                return image(personID:personID,style:fallback)
            }
            // A crop that has not been committed is never cached as a saved
            // artwork; committed immutable IDs can use the regular row cache.
            guard draftImage == nil else { return userImagePreview(userImage,style:value) }
            let key = "user|\(id.uuidString)|\(value.shape)|\(value.background)|\(value.border ?? -1)" as NSString
            if let cached = cache.object(forKey:key) { return cached }
            let rendered = userImagePreview(userImage,style:value)
            cache.countLimit = 96
            cache.setObject(rendered,forKey:key)
            return rendered
        }
        let name = assetName(value.artwork)
        let key = (style == nil ? name : name + "|\(value.shape)|\(value.background)|\(value.ink)|\(value.face)|\(value.border ?? -1)|\(value.faceColorEnabled == true)|\(ManualDialogueEyewear.effective(value).rawValue)") as NSString
        if let image = cache.object(forKey: key) { return image }
        let size = CGSize(width: 48, height: 48)
        let rect = CGRect(origin: .zero, size: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let result = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let radius: CGFloat = style == nil ? 5 : value.shape == .circle ? size.width / 2 : value.shape == .rounded ? 6 : 0
            UIBezierPath(roundedRect: rect, cornerRadius: radius).addClip()
            let ink = ManualDialogueAvatarStyle.color(value.ink)
            let face = ManualDialogueAvatarStyle.color(value.face)
            ManualDialogueAvatarStyle.color(value.background).setFill()
            UIRectFill(rect)
            let full = UIImage(named: name + "Full") ?? UIImage(named: name)
            let outer = UIImage(named: name + "Outer")
            let inner = innerMasks(name)
            let artwork = artworkByID[value.artwork]
            // The same independent separator is composited last whenever
            // the artwork has one, regardless of the optional face underlay.
            let separator = artwork?.separator == true ? UIImage(named: name + "Separator") : nil
            if value.artwork==unknownArtwork {
                UIImage(systemName:"questionmark")?.withTintColor(ink,renderingMode:.alwaysOriginal).draw(in:rect.insetBy(dx:10,dy:10))
            } else if artwork?.originalColor == true, let full {
                full.draw(in: rect)
            } else if artwork?.portraitSkin != nil, let full,
               let mask = UIImage(named: name + "PortraitMask"),
               let colored = tonalPortrait(full: full, mask: mask, tintMask: UIImage(named: name + "PortraitTint"),
                                            ink: value.ink, face: value.face) {
                colored.draw(in: rect)
            } else if hasOptionalFaceMask(value.artwork), let outer {
                // This mask fills only the closed face/neck cutout. Leave the
                // skin area transparent until color is enabled, and draw the
                // contour above the underlay to preserve crisp edges.
                if value.faceColorEnabled == true {
                    for mask in inner { mask.withTintColor(face, renderingMode: .alwaysOriginal).draw(in: rect) }
                }
                outer.withTintColor(ink, renderingMode: .alwaysOriginal).draw(in: rect)
            } else if style == nil && separator == nil, let full {
                full.draw(in: rect)
            } else if let outer {
                // Selection 06 specifies outer, then the face/neck inner layer,
                // then the independent separator mask.
                outer.withTintColor(ink, renderingMode: .alwaysOriginal).draw(in: rect)
                for mask in inner { mask.withTintColor(face, renderingMode: .alwaysOriginal).draw(in: rect) }
            } else if let inkMask = UIImage(named: name + "Ink") {
                for mask in inner { mask.withTintColor(face, renderingMode: .alwaysOriginal).draw(in: rect) }
                inkMask.withTintColor(ink, renderingMode: .alwaysOriginal).draw(in: rect)
            } else if let full {
                if artworkByID[value.artwork]?.outer == false {
                    // The Full files without separate outer masks in selection 06
                    // are monochrome transparent silhouettes.
                    full.withTintColor(ink, renderingMode: .alwaysOriginal).draw(in: rect)
                } else {
                    full.draw(in: rect)
                }
            } else {
                // A missing artwork must not prevent rendering.
                UIImage(systemName: "person.crop.circle")?
                    .withTintColor(ink, renderingMode: .alwaysOriginal).draw(in: rect.insetBy(dx: 6, dy: 6))
            }
            separator?.withTintColor(ink, renderingMode: .alwaysOriginal)
                .draw(in: rect, blendMode: .normal, alpha: catalogData.separatorOpacity)
            ManualDialogueEyewear.draw(value,in:rect,color:ink)
            if let border = value.border {
                let path = UIBezierPath(roundedRect: rect.insetBy(dx: 1.5, dy: 1.5), cornerRadius: max(0, radius - 1.5))
                path.lineWidth = 3
                ManualDialogueAvatarStyle.color(border).setStroke()
                path.stroke()
            }
        }.withRenderingMode(.alwaysOriginal)
        cache.countLimit = 96
        cache.setObject(result, forKey: key)
        return result
    }

    static func userImagePreview(_ image: UIImage, style: ManualDialogueAvatarStyle, size: CGFloat = 48) -> UIImage {
        let rect = CGRect(x:0,y:0,width:size,height:size)
        let format = UIGraphicsImageRendererFormat(); format.scale = max(1,min(3,144/size))
        return UIGraphicsImageRenderer(size:rect.size,format:format).image { _ in
            let radius = style.shape == .circle ? size/2 : style.shape == .rounded ? size/8 : 0
            UIBezierPath(roundedRect:rect,cornerRadius:radius).addClip()
            ManualDialogueAvatarStyle.color(style.background).setFill()
            UIRectFill(rect)
            image.draw(in:rect)
            if let border = style.border {
                let path = UIBezierPath(roundedRect:rect.insetBy(dx:size/32,dy:size/32),
                    cornerRadius:max(0,radius-size/32))
                path.lineWidth = size/16
                ManualDialogueAvatarStyle.color(border).setStroke()
                path.stroke()
            }
        }.withRenderingMode(.alwaysOriginal)
    }
}

private struct ManualDialogueAvatarEditor: View {
    let personID: String
    let initialCategory: ManualDialogueAvatar.Category?
    let save: (ManualDialogueAvatarStyle?) -> Bool
    let close: () -> Void
    @State var style: ManualDialogueAvatarStyle
    var allowImageManagement = true
    @State private var error = false
    @State private var choosingArtwork = false
    @State private var draftImage: ManualDialogueUserImageStore.Finished?
    @State private var imageRevision=0
    @StateObject private var imageLease=ManualDialogueAvatarEditLease()
    @AccessibilityFocusState(for: .voiceOver) private var artworkFocus: Bool

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    if let image = ManualDialogueAvatar.image(personID: personID, style: style, draftImage: draftImage?.image) {
                        Image(uiImage: image).resizable().frame(width: 96, height: 96)
                            .accessibilityHidden(true)
                    }
                    Spacer()
                }.id(imageRevision)
                Button {
                    choosingArtwork = true
                } label: {
                    HStack {
                        Text(NSLocalizedString("Dialogue_AvatarChooseArtwork", value: "Choose artwork", comment: ""))
                        Spacer()
                        Image(systemName: "chevron.right").foregroundColor(.secondary)
                    }
                }
                .accessibilityIdentifier("DialogueAvatarChooseArtwork")
                .accessibilityValue(style.userImageID == nil ? ManualDialogueAvatar.accessibilityName(style.artwork) :
                    NSLocalizedString("Dialogue_AvatarUserImage",value:"User image",comment:""))
                .accessibilityFocused($artworkFocus)
                Picker(NSLocalizedString("Dialogue_AvatarShape", value: "Background shape", comment: ""), selection: $style.shape) {
                    Text(NSLocalizedString("Dialogue_AvatarRounded", value: "Rounded", comment: "")).tag(ManualDialogueAvatarStyle.Shape.rounded)
                    Text(NSLocalizedString("Dialogue_AvatarCircle", value: "Circle", comment: "")).tag(ManualDialogueAvatarStyle.Shape.circle)
                    Text(NSLocalizedString("Dialogue_AvatarSquare", value: "Square", comment: "")).tag(ManualDialogueAvatarStyle.Shape.square)
                }.accessibilityIdentifier("DialogueAvatarShape")
                ColorPicker(NSLocalizedString("Dialogue_AvatarBackground", value: "Background color", comment: ""),
                            selection: color($style.background), supportsOpacity: false)
                if style.userImageID == nil && !ManualDialogueAvatar.usesOriginalColors(style.artwork) {
                    ColorPicker(NSLocalizedString("Dialogue_AvatarInk", value: "Silhouette color", comment: ""),
                            selection: color($style.ink), supportsOpacity: false)
                }
                if ManualDialogueEyewear.supports(style) {
                    Picker(NSLocalizedString("Dialogue_Eyewear",value:"Eyewear",comment:""),selection:Binding<ManualDialogueAvatarStyle.Eyewear>(get:{style.eyewear ?? .none},set:{style.eyewear=$0 == .none ? nil:$0})) {
                        ForEach(ManualDialogueAvatarStyle.Eyewear.allCases,id:\.self){Text($0.title).tag($0)}
                    }.accessibilityIdentifier("DialogueAvatarEyewear")
                }
                Toggle(NSLocalizedString("Dialogue_AvatarBorder", value: "Icon border", comment: ""), isOn: Binding(
                    get: { style.border != nil }, set: { style.border = $0 ? (style.border ?? 0x4361ae) : nil }))
                    .accessibilityIdentifier("DialogueAvatarBorder")
                if style.border != nil {
                    ColorPicker(NSLocalizedString("Dialogue_AvatarBorderColor", value: "Border color", comment: ""),
                                selection: Binding(get: { Color(uiColor: ManualDialogueAvatarStyle.color(style.border ?? 0x4361ae)) },
                                                   set: { style.border = ManualDialogueAvatarStyle.rgb(UIColor($0)) }), supportsOpacity: false)
                }
                if style.userImageID != nil {
                    if draftImage == nil && style.userImageID.flatMap(ManualDialogueUserImageStore.shared.image) == nil {
                        Text(NSLocalizedString("Dialogue_AvatarUserImageMissing",value:"This image is not available on this device.",comment:""))
                            .foregroundStyle(.secondary)
                    }
                } else if ManualDialogueAvatar.hasOptionalFaceMask(style.artwork) {
                    Toggle(NSLocalizedString("Dialogue_AvatarEnableFaceColor", value: "Set face color", comment: ""), isOn: Binding(
                        get: { style.faceColorEnabled == true }, set: { style.faceColorEnabled = $0 }))
                        .accessibilityIdentifier("DialogueAvatarEnableFaceColor")
                    if style.faceColorEnabled == true {
                        ColorPicker(NSLocalizedString("Dialogue_AvatarFace", value: "Face color", comment: ""),
                                    selection: color($style.face), supportsOpacity: false)
                            .accessibilityIdentifier("DialogueAvatarFaceColor")
                    }
                } else if ManualDialogueAvatar.hasFaceMask(style.artwork) {
                    ColorPicker(NSLocalizedString("Dialogue_AvatarFace", value: "Face color", comment: ""),
                                selection: color($style.face), supportsOpacity: false)
                        .accessibilityIdentifier("DialogueAvatarFaceColor")
                } else {
                    Text(NSLocalizedString("Dialogue_AvatarNoFace", value: "This silhouette has no separate face color.", comment: ""))
                        .foregroundStyle(.secondary)
                }
            }
            Button(NSLocalizedString("Dialogue_AvatarRestore", value: "Restore original icon", comment: "")) { commit(nil) }
        }
        .navigationTitle(NSLocalizedString("Dialogue_AvatarEdit", value: "Edit character icon", comment: ""))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .onAppear { imageLease.select(style.userImageID) }
        .onReceive(NotificationCenter.default.publisher(for:ManualDialogueUserImageStore.changed)){_ in imageRevision &+= 1}
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "")) { close() }
                    .accessibilityIdentifier("DialogueAvatarCancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "")) { commit(style) }
                    .accessibilityIdentifier("DialogueAvatarSave")
            }
        }
        .alert(NSLocalizedString("IrodoriL10n_Could_not_save_results", value: "Could not save results", comment: ""), isPresented: $error) {}
        .fullScreenCover(isPresented: $choosingArtwork, onDismiss: { artworkFocus = true }) {
            ManualDialogueAvatarArtworkPicker(personID: personID, style: style, initialCategory: initialCategory,
                draftImage: draftImage, allowImageManagement:allowImageManagement) { artwork in
                style.artwork = artwork
                imageLease.select(nil)
                style.userImageID = nil
                draftImage = nil
                if !ManualDialogueEyewear.supports(style) {style.eyewear=nil}
                choosingArtwork = false
            } chooseUserImage: { id, finished in
                imageLease.select(id)
                style.userImageID = id
                style.eyewear=nil
                draftImage = finished
                choosingArtwork = false
            } cancel: {
                choosingArtwork = false
            }
        }
    }

    private func commit(_ value: ManualDialogueAvatarStyle?) {
        if let draftImage, let id = value?.userImageID {
            if ManualDialogueUserImageStore.shared.commit(draftImage,id:id,savePerson:{ save(value) }) { close() }
            else { error = true }
        } else if save(value) { close() } else { error = true }
    }
    private func color(_ rgb: Binding<Int>) -> Binding<Color> {
        Binding(get: { Color(uiColor: ManualDialogueAvatarStyle.color(rgb.wrappedValue)) },
                set: { rgb.wrappedValue = ManualDialogueAvatarStyle.rgb(UIColor($0)) })
    }
}

/// Observe the public UIScrollView offset/insets rather than estimating the
/// position from a lazy grid row (which may not exist when off-screen).
private final class AvatarArtworkScrollObserverView:UIView {
    var changed:((Bool)->Void)?
    private weak var scroll:UIScrollView?
    private var offsetObservation:NSKeyValueObservation?
    private var insetObservation:NSKeyValueObservation?
    private var last:Bool?
    override func didMoveToWindow() { super.didMoveToWindow(); attach() }
    override func layoutSubviews() { super.layoutSubviews(); attach() }
    private func attach() {
        var ancestor=superview
        while let view=ancestor,!(view is UIScrollView) { ancestor=view.superview }
        let target=window == nil ? nil : ancestor as? UIScrollView
        if scroll !== target {
            offsetObservation=nil;insetObservation=nil;scroll=target;last=nil
            if let target {
                offsetObservation=target.observe(\.contentOffset,options:[.new]){[weak self] _,_ in self?.schedule() }
                insetObservation=target.observe(\.contentInset,options:[.new]){[weak self] _,_ in self?.schedule() }
            }
        }
        schedule()
    }
    private func schedule() {
        DispatchQueue.main.async { [weak self] in
            guard let self,let scroll=self.scroll else { return }
            let atTop=scroll.contentOffset.y <= -scroll.adjustedContentInset.top+1
            if self.last != atTop { self.last=atTop;self.changed?(atTop) }
        }
    }
}
private struct AvatarArtworkScrollObserver:UIViewRepresentable {
    let changed:(Bool)->Void
    func makeUIView(context:Context)->AvatarArtworkScrollObserverView {
        let view=AvatarArtworkScrollObserverView();view.isUserInteractionEnabled=false
        view.isAccessibilityElement=false;return view
    }
    func updateUIView(_ view:AvatarArtworkScrollObserverView,context:Context) { view.changed=changed }
}

private struct ManualDialogueAvatarArtworkPicker: View {
    let personID: String
    let style: ManualDialogueAvatarStyle
    let initialCategory: ManualDialogueAvatar.Category?
    let draftImage: ManualDialogueUserImageStore.Finished?
    var allowImageManagement = true
    let choose: (Int) -> Void
    let chooseUserImage: (UUID, ManualDialogueUserImageStore.Finished?) -> Void
    let cancel: () -> Void
    @State private var didPosition = false
    @State private var jumpToUsers = false
    @State private var atTop = true
    @State private var showManagement = false
    @State private var savedImageIDs:[UUID]=[]
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var waitingForImage = false
    @State private var photoResult: Result<UIImage, Error>?
    @State private var cropSource: AvatarCropSource?
    @State private var importError = false
    private var selected: Int { style.artwork }

    var body: some View {
        NavigationView {
            ScrollViewReader { proxy in
              ScrollView {
                VStack(spacing:0) {
                Color.clear.frame(height:1).id("DialogueAvatarArtworkTop")
                    .background(AvatarArtworkScrollObserver { atTop=$0 })
                    .accessibilityHidden(true)
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(ManualDialogueAvatar.Category.allCases, id: \.self) { category in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(category.title).font(.headline).accessibilityAddTraits(.isHeader)
                                .accessibilityLabel(category.title)
                                .accessibilityIdentifier("DialogueAvatarGroup-\(category.rawValue)")
                            if category == .userImages {
                                if allowImageManagement {
                                Button {
                                    showPhotos = true
                                } label: {
                                    Label(NSLocalizedString("Dialogue_AvatarChoosePhoto",value:"Choose from photos",comment:""),systemImage:"photo")
                                }.accessibilityIdentifier("DialogueAvatarChoosePhoto")
                                Button {
                                    showFiles = true
                                } label: {
                                    Label(NSLocalizedString("Dialogue_AvatarChooseFile",value:"Choose from files",comment:""),systemImage:"folder")
                                }.accessibilityIdentifier("DialogueAvatarChooseFile")
                                Button {
                                    showManagement=true
                                } label: {
                                    Label(NSLocalizedString("Dialogue_AvatarManageUserImages",value:"Manage images",comment:""),systemImage:"gearshape")
                                }.accessibilityIdentifier("DialogueAvatarManageUserImages")
                                Text(NSLocalizedString("Dialogue_AvatarImageCloud",value:"When the app’s iCloud sync is enabled, only cropped images are synced between devices using the same account. Original images and app backups are not included. Images from other accounts are not automatically migrated.",comment:""))
                                    .font(.footnote).foregroundColor(.secondary)
                                }
                                LazyVGrid(columns:[GridItem(.adaptive(minimum:70),spacing:12)],spacing:12) {
                                    if let draftImage, let id = style.userImageID {
                                        userButton(id, image:draftImage.image, finished:draftImage, index:0)
                                    }
                                    ForEach(Array(savedImageIDs.enumerated()),id:\.element) { index,id in
                                        if let image = ManualDialogueUserImageStore.shared.image(id) {
                                            userButton(id,image:image,finished:nil,index:index+(draftImage == nil ? 0 : 1))
                                        }
                                    }
                                }
                            } else {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 12)], spacing: 12) {
                                    ForEach(category.artworks, id: \.self) { artwork in
                                        artworkButton(artwork)
                                    }
                                }
                            }
                        }.id(category)
                    }
                }.padding()
                }
              }
              .accessibilityIdentifier("DialogueAvatarArtworkList")
              .disabled(waitingForImage)
              .onAppear {
                  savedImageIDs=ManualDialogueUserImageStore.shared.ids()
                  guard !didPosition else { return }
                  didPosition = true
                  if let initialCategory { DispatchQueue.main.async { proxy.scrollTo(initialCategory, anchor: .top) } }
              }
              .onReceive(NotificationCenter.default.publisher(for:ManualDialogueUserImageStore.changed)){_ in savedImageIDs=ManualDialogueUserImageStore.shared.ids()}
              .onChange(of:jumpToUsers) { _ in proxy.scrollTo("DialogueAvatarArtworkTop",anchor:.top) }
            }
            .navigationTitle(NSLocalizedString("Dialogue_AvatarChooseArtwork", value: "Choose artwork", comment: ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: ""), action: cancel)
                        .accessibilityIdentifier("DialogueAvatarArtworkCancel")
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button {
                        jumpToUsers.toggle()
                    } label: {
                        Image(systemName:"arrow.up.to.line")
                    }.disabled(atTop || waitingForImage)
                        .accessibilityLabel(NSLocalizedString("Dialogue_AvatarScrollTop",value:"Scroll to top",comment:""))
                        .accessibilityIdentifier("DialogueAvatarUserImagesJump")
                }
            }
            .overlay {
                if waitingForImage { ProgressView().padding().background(.regularMaterial).cornerRadius(8) }
            }
            .sheet(isPresented:$showPhotos,onDismiss:{
                if let result = photoResult { photoResult = nil; accept(result) }
            }) {
                AvatarPhotoPicker { result in
                    photoResult = result; showPhotos = false
                }.interactiveDismissDisabled()
            }
            .sheet(isPresented:$showManagement,onDismiss:{
                savedImageIDs=ManualDialogueUserImageStore.shared.ids()
            }) {
                ManualDialogueAvatarUserImageManager(editingImageID:style.userImageID)
            }
            .fileImporter(isPresented:$showFiles,allowedContentTypes:[.image],allowsMultipleSelection:false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    waitingForImage = true
                    DispatchQueue.global(qos:.userInitiated).async {
                        let image = Result { try ManualDialogueUserImageStore.loadExternalFile(url) }
                        DispatchQueue.main.async { waitingForImage = false; accept(image) }
                    }
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { importError = true }
                }
            }
            .sheet(item:$cropSource) { source in
                AvatarCropView(source:source.image,style:style) { finished in
                    cropSource = nil
                    chooseUserImage(UUID(),finished)
                }
            }
            .alert(NSLocalizedString("Dialogue_AvatarImageReadFailed",value:"Could not read the image.",comment:""),isPresented:$importError) {}
        }.navigationViewStyle(.stack)
    }

    private func accept(_ result:Result<UIImage,Error>) {
        switch result {
        case .success(let image): cropSource = AvatarCropSource(image:image)
        case .failure: importError = true
        }
    }

    private func userButton(_ id:UUID,image:UIImage,finished:ManualDialogueUserImageStore.Finished?,index:Int) -> some View {
        Button { chooseUserImage(id,finished) } label: {
            VStack(spacing:5) {
                Image(uiImage:ManualDialogueAvatar.userImagePreview(image,style:style))
                    .resizable().frame(width:56,height:56).accessibilityHidden(true)
                Image(systemName:style.userImageID == id ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(.accentColor).accessibilityHidden(true)
            }.padding(6).frame(maxWidth:.infinity)
        }.buttonStyle(.plain)
            .accessibilityLabel(String(format:NSLocalizedString("Dialogue_AvatarSavedUserImage",value:"User image %d",comment:""),index+1))
            .accessibilityAddTraits(style.userImageID == id ? .isSelected : [])
            .accessibilityIdentifier("DialogueAvatarSavedImage-\(id.uuidString)")
    }

    private func artworkButton(_ artwork: Int) -> some View {
        var preview = style
        preview.artwork = artwork
        preview.userImageID = nil
        return Button { choose(artwork) } label: {
            VStack(spacing: 5) {
                if let image = ManualDialogueAvatar.image(personID: personID, style: preview) {
                    Image(uiImage: image).resizable().frame(width: 56, height: 56)
                        .accessibilityLabel(Text("")).accessibilityHidden(true)
                }
                Image(systemName: style.userImageID == nil && selected == artwork ? "checkmark.circle.fill" : "circle").foregroundColor(.accentColor)
                    .accessibilityLabel(Text("")).accessibilityHidden(true)
            }
            .padding(6)
            .frame(maxWidth: .infinity)
            .background(style.userImageID == nil && selected == artwork ? Color.accentColor.opacity(0.12) : Color.clear)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ManualDialogueAvatar.accessibilityName(artwork))
        .accessibilityAddTraits(style.userImageID == nil && selected == artwork ? .isSelected : [])
        .accessibilityIdentifier("DialogueAvatarArtwork-\(artwork)")
    }
}

private struct ManualDialogueAvatarUserImageManager: View {
    let editingImageID:UUID?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var reservations=ManualDialogueAvatarImageReservations.shared
    @State private var ids:[UUID]=[]
    @State private var references:[UUID:[ManualDialogueUserImageStore.Reference]]?
    @State private var token:NotificationToken?
    @State private var novelToken:NotificationToken?
    @State private var dialog:Dialog?
    @State private var forced:ForceConfirmation?
    private let store=ManualDialogueUserImageStore.shared
    private struct ForceConfirmation:Identifiable {
        let id:UUID
        let references:[ManualDialogueUserImageStore.Reference]
    }
    private enum Dialog:Identifiable {
        case delete(UUID),message(String)
        var id:String { switch self {case .delete(let id):return id.uuidString;case .message(let message):return message} }
    }
    var body:some View {
        NavigationView {
            List {
                if ids.isEmpty {
                    Text(NSLocalizedString("Dialogue_AvatarNoSavedUserImages",value:"No saved user images.",comment:""))
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(ids.enumerated()),id:\.element) { index,id in
                    HStack(spacing:12) {
                        if let image=store.image(id) {
                            Image(uiImage:image).resizable().aspectRatio(contentMode:.fit)
                                .frame(width:56,height:56).accessibilityHidden(true)
                        }
                        VStack(alignment:.leading,spacing:4) {
                            Text(String(format:NSLocalizedString("Dialogue_AvatarSavedUserImage",value:"User image %d",comment:""),index+1))
                            Text(usageLabel(id)).font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("DialogueAvatarImageUsage-\(id.uuidString)")
                            ForEach(references?[id] ?? []) { reference in
                                Text(reference.label).font(.caption).accessibilityIdentifier("DialogueAvatarImageReference-\(reference.id)")
                            }
                            if isReserved(id) {
                                Text(NSLocalizedString("Dialogue_AvatarImageInEdit",value:"Selected in an open editor",comment:""))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength:4)
                        Button(role:.destructive) {
                            dialog = .delete(id)
                        } label: {
                            Image(systemName:"trash")
                                .padding(8)
                        }.buttonStyle(.borderless)
                            .disabled(references == nil || !(references?[id] ?? []).isEmpty || isReserved(id))
                            .accessibilityLabel(NSLocalizedString("Dialogue_AvatarDeleteUserImage",value:"Delete image",comment:""))
                            .accessibilityIdentifier("DialogueAvatarDeleteImage-\(id.uuidString)")
                        if let uses=references?[id],!uses.isEmpty {
                            Button(role:.destructive){forced = .init(id:id,references:uses)} label:{Text(NSLocalizedString("Dialogue_AvatarForceDeleteShort",value:"Delete anyway",comment:"" )).font(.caption).multilineTextAlignment(.center)}
                                .buttonStyle(.borderless).disabled(isReserved(id))
                                .accessibilityLabel(NSLocalizedString("Dialogue_AvatarForceDelete",value:"Delete image in use",comment:""))
                                .accessibilityIdentifier("DialogueAvatarForceDeleteImage-\(id.uuidString)")
                        }
                    }
                }.onMove{source,destination in
                    var order=ids;order.move(fromOffsets:source,toOffset:destination)
                    do{try store.reorder(order);ids=order}catch{dialog = .message(NSLocalizedString("Dialogue_AvatarOrderFailed",value:"Could not save image order.",comment:""));subscribe()}
                }
            }
            .navigationTitle(NSLocalizedString("Dialogue_AvatarManageUserImagesTitle",value:"Manage user images",comment:""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.navigationBarLeading){EditButton().disabled(ids.count<2)}
                ToolbarItem(placement:.confirmationAction) {
                    Button(NSLocalizedString("Dialogue_AvatarManageDone",value:"Done",comment:"")) { dismiss() }
                        .accessibilityIdentifier("DialogueAvatarImageManagerDone")
                }
            }
            .onAppear { subscribe() }
            .onReceive(NotificationCenter.default.publisher(for:ManualDialogueUserImageStore.changed)){_ in ids=store.ids()}
            .onDisappear { token?.invalidate();token=nil;novelToken?.invalidate();novelToken=nil }
            .sheet(item:$forced){confirmation in
                NavigationView {
                    List {
                        Text(NSLocalizedString("Dialogue_AvatarForceDeleteConfirm",value:"These characters will use their default icon on this device. Their image reference, other icon settings, name, voice and dialogue assignments will not be changed.",comment:""))
                        ForEach(confirmation.references){Text($0.label)}
                        Button(NSLocalizedString("Dialogue_AvatarForceDelete",value:"Delete image in use",comment:""),role:.destructive){forced=nil;delete(confirmation.id,confirmed:confirmation.references)}
                            .accessibilityIdentifier("DialogueAvatarForceDeleteConfirm")
                    }.navigationTitle(NSLocalizedString("Dialogue_AvatarForceDelete",value:"Delete image in use",comment:""))
                        .navigationBarTitleDisplayMode(.inline).toolbar{ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:"")){forced=nil}.accessibilityIdentifier("DialogueAvatarForceDeleteCancel")}}
                }.navigationViewStyle(.stack)
            }
            .alert(item:$dialog) { value in
                switch value {
                case .delete(let id):
                    return Alert(title:Text(NSLocalizedString("Dialogue_AvatarDeleteUserImage",value:"Delete image",comment:"")),
                        message:Text(NSLocalizedString("Dialogue_AvatarDeleteUserImageConfirm",value:"Delete this unused image from this device? This cannot be undone.",comment:"")),
                        primaryButton:.destructive(Text(NSLocalizedString("Dialogue_AvatarDeleteUserImage",value:"Delete image",comment:""))){delete(id)},
                        secondaryButton:.cancel(Text(NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""))))
                case .message(let message):
                    return Alert(title:Text(message),dismissButton:.default(Text("OK")))
                }
            }
        }.navigationViewStyle(.stack)
    }
    private func usageLabel(_ id:UUID)->String {
        guard let references else { return NSLocalizedString("Dialogue_AvatarImageUsageUnknown",value:"Usage could not be checked",comment:"") }
        let count=references[id]?.count ?? 0
        return count == 0 ? NSLocalizedString("Dialogue_AvatarImageUnused",value:"Not used",comment:"") :
            String(format:NSLocalizedString("Dialogue_AvatarImageInUseCount",value:"Used by %d characters",comment:""),count)
    }
    private func isReserved(_ id:UUID)->Bool { editingImageID == id || reservations.contains(id) }
    private func subscribe() {
        if let entries=try? store.syncEntries(){for (id,entry) in entries where entry.deleted{try? store.cleanupDeleted(id,reserved:isReserved(id))}}
        ids=store.ids();token?.invalidate();token=nil;novelToken?.invalidate();novelToken=nil
        do {
            let realm=try RealmUtil.GetRealm()
            references=ManualDialogueUserImageStore.references(realm:realm)
            token=realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false").observe { change in
                switch change {
                case .initial,.update: references=ManualDialogueUserImageStore.references(realm:realm)
                case .error: references=nil
                }
            }
            novelToken=realm.objects(RealmNovel.self).observe{change in
                switch change {case .initial,.update:references=ManualDialogueUserImageStore.references(realm:realm);case .error:references=nil}
            }
        } catch { references=nil }
    }
    private func delete(_ id:UUID,confirmed:[ManualDialogueUserImageStore.Reference]?=nil) {
        do {
            let realm=try RealmUtil.GetRealm()
            // The write lock excludes concurrent writes to this local Realm
            // between checking references and removing the file. No person
            // record or iCloud-setting value is changed by the transaction.
            try realm.write {
                if let confirmed {try store.removeConfirmed(id,confirmed:confirmed,current:{ManualDialogueUserImageStore.references(realm:realm)[id] ?? []},reserved:{isReserved(id)})}
                else{try store.removeUnused(id,usage:{ ManualDialogueUserImageStore.usageCounts(realm:realm)[id] ?? 0 },reserved:{ isReserved(id) })}
            }
            subscribe()
        } catch ManualDialogueUserImageStore.Failure.referencesChanged {
            subscribe()
            DispatchQueue.main.async {dialog = .message(NSLocalizedString("Dialogue_AvatarReferencesChanged",value:"The characters using this image changed. Nothing was deleted. Review the current list and confirm again.",comment:""))}
        } catch ManualDialogueUserImageStore.Failure.deletionPending {
            subscribe()
            DispatchQueue.main.async {dialog = .message(NSLocalizedString("Dialogue_AvatarDeletionPending",value:"The image is marked deleted, but the local file could not be removed. Opening image management retries the removal.",comment:""))}
        } catch ManualDialogueUserImageStore.Failure.inUse {
            subscribe()
            DispatchQueue.main.async { dialog = .message(NSLocalizedString("Dialogue_AvatarImageBecameInUse",value:"This image is now in use and was not deleted.",comment:"")) }
        } catch {
            subscribe()
            DispatchQueue.main.async { dialog = .message(NSLocalizedString("Dialogue_AvatarImageDeleteFailed",value:"Could not delete the image.",comment:"")) }
        }
    }
}

private struct AvatarCropSource: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct AvatarPhotoPicker: UIViewControllerRepresentable {
    let completion: (Result<UIImage,Error>?) -> Void
    func makeUIViewController(context:Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration:configuration)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller:PHPickerViewController,context:Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(completion:completion) }
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let completion: (Result<UIImage,Error>?) -> Void
        init(completion:@escaping (Result<UIImage,Error>?) -> Void) { self.completion = completion }
        func picker(_ picker:PHPickerViewController,didFinishPicking results:[PHPickerResult]) {
            guard let provider = results.first?.itemProvider else { completion(nil); return }
            let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to:.image) == true }
                ?? UTType.image.identifier
            provider.loadFileRepresentation(forTypeIdentifier:type) { url,error in
                // The system destroys this temporary file when this callback
                // returns. Decode the bounded thumbnail here, not later.
                let result = Result {
                    guard let url else { throw error ?? ManualDialogueUserImageStore.Failure.invalidImage }
                    return try ManualDialogueUserImageStore.loadSource(url)
                }
                DispatchQueue.main.async { self.completion(result) }
            }
        }
    }
}

private final class AvatarCropGestureView: UIView,UIGestureRecognizerDelegate {
    private let imageView=UIImageView()
    private var source:UIImage?
    private var style:ManualDialogueAvatarStyle?
    private var state=ManualDialogueCropState()
    private var previousMidpoint=CGPoint.zero
    private var lastSize:CGSize = .zero
    var changed:((ManualDialogueCropState)->Void)?
    private lazy var pan:UIPanGestureRecognizer = {
        let gesture=UIPanGestureRecognizer(target:self,action:#selector(panned(_:)))
        gesture.maximumNumberOfTouches=1; gesture.delegate=self
        return gesture
    }()
    private lazy var pinch:UIPinchGestureRecognizer = {
        let gesture=UIPinchGestureRecognizer(target:self,action:#selector(pinched(_:)))
        gesture.delegate=self; return gesture
    }()
    override init(frame:CGRect) {
        super.init(frame:frame)
        clipsToBounds=true
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled=false
        imageView.isAccessibilityElement=false
        addSubview(imageView)
        addGestureRecognizer(pan);addGestureRecognizer(pinch)
        isAccessibilityElement=true;accessibilityTraits = .image
        accessibilityIdentifier="DialogueAvatarCropPreview"
        accessibilityLabel=NSLocalizedString("Dialogue_AvatarCropPreview",value:"Crop preview",comment:"")
        accessibilityHint=NSLocalizedString("Dialogue_AvatarCropGestureHint",value:"Drag to move or pinch to zoom. You can also adjust the sliders below.",comment:"")
    }
    required init?(coder:NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame=bounds
        if lastSize != bounds.size { lastSize=bounds.size; render() }
    }
    func configure(source:UIImage,style:ManualDialogueAvatarStyle,state:ManualDialogueCropState) {
        let needsRender = self.source !== source || self.style != style || self.state != state
        self.source=source;self.style=style;self.state=state
        if needsRender { render() }
    }
    private func render() {
        guard let source,let style,bounds.width > 0,
              let crop=ManualDialogueUserImageStore.crop(source,state:state) else { return }
        imageView.image=ManualDialogueAvatar.userImagePreview(crop,style:style,size:min(512,max(144,bounds.width*UIScreen.main.scale)))
    }
    private func apply(_ next:ManualDialogueCropState) {
        guard next != state else { return }
        state=next;render();changed?(next)
    }
    private var imageSize:CGSize? {
        guard let cg=source?.cgImage else { return nil }
        return CGSize(width:cg.width,height:cg.height)
    }
    @objc private func panned(_ gesture:UIPanGestureRecognizer) {
        guard let imageSize else { return }
        if gesture.state == .began { gesture.setTranslation(.zero,in:self);return }
        guard gesture.state == .changed,gesture.numberOfTouches == 1,
              pinch.state != .began,pinch.state != .changed else { return }
        let delta=gesture.translation(in:self);gesture.setTranslation(.zero,in:self)
        var next=state;next.drag(by:delta,frameSide:bounds.width,imageSize:imageSize);apply(next)
    }
    @objc private func pinched(_ gesture:UIPinchGestureRecognizer) {
        guard let imageSize else { return }
        let midpoint=gesture.location(in:self)
        if gesture.state == .began { previousMidpoint=midpoint;gesture.scale=1;return }
        guard gesture.state == .changed else { return }
        var next=state
        next.pinch(scale:gesture.scale,from:previousMidpoint,to:midpoint,frameSide:bounds.width,imageSize:imageSize)
        previousMidpoint=midpoint;gesture.scale=1
        apply(next)
    }
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldRecognizeSimultaneouslyWith other:UIGestureRecognizer)->Bool {
        (gestureRecognizer === pan && other === pinch) || (gestureRecognizer === pinch && other === pan)
    }
    // A drag starting INSIDE the crop belongs to the image. Outside it,
    // including the controls, the enclosing ScrollView still scrolls normally.
    func gestureRecognizer(_ gestureRecognizer:UIGestureRecognizer,shouldBeRequiredToFailBy other:UIGestureRecognizer)->Bool {
        guard let scroll=other.view as? UIScrollView,isDescendant(of:scroll) else { return false }
        return other === scroll.panGestureRecognizer
    }
}

private struct AvatarCropGesturePreview:UIViewRepresentable {
    let source:UIImage
    let style:ManualDialogueAvatarStyle
    @Binding var state:ManualDialogueCropState
    func makeUIView(context:Context)->AvatarCropGestureView { AvatarCropGestureView(frame:.zero) }
    func updateUIView(_ view:AvatarCropGestureView,context:Context) {
        view.changed={ state=$0 }
        view.configure(source:source,style:style,state:state)
    }
}

private struct AvatarCropControlsHeight:PreferenceKey {
    static var defaultValue:CGFloat=0
    static func reduce(value:inout CGFloat,nextValue:()->CGFloat) { value=max(value,nextValue()) }
}

private struct AvatarCropView: View {
    let source:UIImage
    let style:ManualDialogueAvatarStyle
    let finish:(ManualDialogueUserImageStore.Finished)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var state=ManualDialogueCropState()
    @State private var controlsHeight:CGFloat=0
    @State private var error = false
    var body:some View {
        NavigationView {
            GeometryReader { geometry in
                let availableWidth=max(1,geometry.size.width-32)
                let reserved=controlsHeight > 0 ? controlsHeight : 235
                let previewSize=min(availableWidth,max(100,geometry.size.height-reserved-44))
                ScrollView {
                    VStack(spacing:12) {
                        AvatarCropGesturePreview(source:source,style:style,state:$state)
                            .frame(width:previewSize,height:previewSize)
                            .overlay { Rectangle().strokeBorder(Color.secondary.opacity(0.45),lineWidth:1).allowsHitTesting(false).accessibilityHidden(true) }
                        VStack(spacing:12) {
                            slider("Dialogue_AvatarCropZoom","Zoom",value:$state.zoom,range:1...4)
                            slider("Dialogue_AvatarCropHorizontal","Horizontal position",value:$state.x,range:-1...1)
                            slider("Dialogue_AvatarCropVertical","Vertical position",value:$state.y,range:-1...1)
                            Button(NSLocalizedString("Dialogue_AvatarCropCenter",value:"Reset to center",comment:"")) { state=ManualDialogueCropState() }
                                .accessibilityIdentifier("DialogueAvatarCropCenter")
                        }.frame(maxWidth:.infinity)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key:AvatarCropControlsHeight.self,value:proxy.size.height)
                            })
                    }
                    .padding(16)
                    .frame(maxWidth:.infinity)
                }
                .accessibilityIdentifier("DialogueAvatarCropScroll")
                .onPreferenceChange(AvatarCropControlsHeight.self) { controlsHeight=$0 }
            }
            .navigationTitle(NSLocalizedString("Dialogue_AvatarCropTitle",value:"Crop image",comment:""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:"")) { dismiss() }
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button(NSLocalizedString("Dialogue_AvatarCropUse",value:"Use image",comment:"")) {
                        guard let crop = ManualDialogueUserImageStore.crop(source,state:state),
                              let result = try? ManualDialogueUserImageStore.finish(crop) else { error=true; return }
                        finish(result)
                    }.accessibilityIdentifier("DialogueAvatarCropUse")
                }
            }
            .alert(NSLocalizedString("Dialogue_AvatarImageReadFailed",value:"Could not read the image.",comment:""),isPresented:$error) {}
        }.navigationViewStyle(.stack)
    }
    private func slider(_ key:String,_ title:String,value:Binding<Double>,range:ClosedRange<Double>) -> some View {
        VStack(alignment:.leading) {
            Text(NSLocalizedString(key,value:title,comment:"")).accessibilityHidden(true)
            Slider(value:value,in:range,step:0.05)
                .accessibilityLabel(NSLocalizedString(key,value:title,comment:""))
                .accessibilityIdentifier(key)
        }
    }
}

private final class ManualDialogueGutterButton: UIButton {
    private let avatar = UIImageView()
    private var labelLeading: NSLayoutConstraint!
    private let stack = UIStackView()
    private let rows = (0..<3).map { _ in UILabel() }
    var displayedLines: [String] = []
    override init(frame: CGRect) {
        super.init(frame: frame)
        stack.axis = .vertical; stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false; stack.isUserInteractionEnabled = false
        addSubview(stack)
        avatar.contentMode = .scaleAspectFit
        avatar.backgroundColor = .white
        avatar.layer.cornerRadius = 5
        avatar.clipsToBounds = true
        avatar.isUserInteractionEnabled = false
        addSubview(avatar)
        labelLeading = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3)
        for (i,label) in rows.enumerated() {
            label.font = .systemFont(ofSize: i == 2 ? 11 : 14, weight: .semibold)
            label.numberOfLines = 1; label.lineBreakMode = .byTruncatingTail; label.textColor = .link
            stack.addArrangedSubview(label)
        }
        NSLayoutConstraint.activate([labelLeading, stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3), stack.topAnchor.constraint(equalTo: topAnchor, constant: 1), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)])
        layer.cornerRadius = 5; isAccessibilityElement = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || (!avatar.isHidden && avatar.frame.contains(point))
    }
    func setAvatar(_ image: UIImage?, size: CGFloat, custom: Bool, textColor: UIColor) {
        avatar.image = image?.withRenderingMode(.alwaysOriginal)
        avatar.backgroundColor = custom ? .clear : .white
        avatar.layer.cornerRadius = custom ? 0 : 5
        rows.forEach { $0.textColor = textColor }
        avatar.isHidden = image == nil
        avatar.frame = CGRect(x: 0, y: 0, width: size, height: size)
        labelLeading.constant = image == nil ? 3 : size + 6
    }
    func setLines(_ lines: [String], conflictColor: UIColor?, lineHeight: CGFloat) {
        displayedLines = lines; accessibilityLabel = lines.joined(separator: "。")
        let badge = NSLocalizedString("Dialogue_AICandidate", value: "AI candidate", comment: "")
        let warning = NSLocalizedString("Dialogue_CompetingCandidates", value: "Candidates disagree", comment: "")
        for (i, label) in rows.enumerated() {
            label.isHidden = i >= lines.count
            guard i < lines.count else { label.attributedText = nil; continue }
            let font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 14, weight: .semibold),
                maximumPointSize: max(14, min(20, (lineHeight - 2) / 1.2)), compatibleWith: traitCollection)
            let text = NSMutableAttributedString(string: lines[i], attributes: [
                .font: font, .foregroundColor: label.textColor ?? UIColor.label
            ])
            let range = (lines[i] as NSString).range(of: badge)
            if range.location != NSNotFound {
                text.addAttribute(.font, value: UIFont.systemFont(ofSize: 11, weight: .bold), range: range)
            }
            let warningRange = (lines[i] as NSString).range(of: warning)
            if let conflictColor, warningRange.location != NSNotFound {
                text.addAttributes([.foregroundColor: conflictColor, .font: UIFont.systemFont(ofSize: font.pointSize, weight: .bold)], range: warningRange)
            }
            label.attributedText = text
        }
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
    #if DEBUG && targetEnvironment(simulator)
    // Only the separately configured Development fixture can inject this.
    // The callback owns the synthetic store; never use the ordinary write path.
    var isolatedDialogueReviewActions:AIReviewCloudBoundary.IsolatedBootstrapGate.DialogueReviewActions?
    var isolatedDialogueReviewRefresh:(()->Void)?
    var isolatedOfflineBatchEntry:(()->Void)?
    struct IsolatedMergeActions {
        let preview: (String,String) throws -> ManualPersonMaintenance.Preview
        let commit: (ManualPersonMaintenance.Preview,String) throws -> Void
        let voiceLabels: () -> [String:String]
    }
    var isolatedMergeActions: IsolatedMergeActions?
    var isolatedTrialAssignment: ((Int, String, [NSRange], String?) throws -> Void)?
    private struct IsolatedPage {let content:String;let chapter:Int;let last:Int;let rule:DialogueDetectionRule}
    private struct IsolatedSource {
        let page:(Int)->IsolatedPage?
        let metadata:(Int)->([Person],[Assignment])
    }
    private var isolatedSource:IsolatedSource?

    /// No route installs this provider in the normal app. The fixture must
    /// explicitly supply an in-memory store and one scoped synthetic novel.
    static func makeIsolatedPreview(realm:Realm,novelID:String,chapter:Int=1,
                                    actions:AIReviewCloudBoundary.IsolatedBootstrapGate.DialogueReviewActions?=nil,
                                    currentState: AIReviewCloudBoundary.CurrentAssignment.Store? = nil)->ManualDialogueViewController? {
        guard Thread.isMainThread, !realm.isInWriteTransaction else { return nil }
        let testSource = realm.configuration.inMemoryIdentifier != nil ||
            (actions == nil && currentState == nil &&
             AIAnalysisRealmStore.IsolatedAuthoredEnrollment.visibilityIsAuthorized(realm, novel: novelID, chapter: chapter))
        guard testSource,
              currentState?.supportsPreview(realm) ?? true,
              let book=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),book.type == .UserCreated,
              DialogueRuleStore.configured(realm:realm,novelID:novelID) != nil else{return nil}
        let editor=ManualDialogueViewController(style:.plain)
        editor.novelID=novelID;editor.chapterNumber=chapter
        editor.isolatedSource=IsolatedSource(page:{ requested in
            guard let book=RealmNovel.SearchNovelWith(realm:realm,novelID:novelID),
                  let rule=DialogueRuleStore.configured(realm:realm,novelID:novelID) else{return nil}
            let last=max(1,book.lastChapterNumber ?? 1),page=min(max(1,requested),last)
            guard let story=DialogueRuleStore.persistedStory(realm:realm,novelID:novelID,chapter:page) else{return nil}
            return .init(content:story.content,chapter:page,last:last,rule:rule)
        },metadata:{ chapter in
            let people=realm.objects(RealmManualDialoguePerson.self)
                .filter("isDeleted = false AND novelID = %@ AND aiReviewState != %@",novelID,AIAnalysisRealmStore.rejectedState)
                .map{Person(id:$0.id,name:$0.name,speakerID:$0.speakerID,aliasesJSON:$0.aliasesJSON,avatar:nil,pending:$0.aiReviewState==AIAnalysisRealmStore.pendingState)}
                .sorted{$0.name<$1.name}
            let assigned=FixedChapterDialogueAssignments.rows(realm,novelID:novelID,chapter:chapter)
                .sorted{$0.updatedDate>$1.updatedDate}
                .filter { currentState?.includesEffectiveRow($0) ?? ManualDialogueStore.includesAssignment($0, realm: realm) }
                .compactMap { row -> Assignment? in
                    guard let id = row.kind=="person" ? ManualDialogueStore.effectivePersonID(realm:realm,novel:novelID,id:row.personID) : row.personID else{return nil}
                    return Assignment(id:row.id,range:NSRange(location:row.location,length:row.length),hash:row.contentHash,
                                      kind:row.kind,personID:id,speakerID:"",pending:row.aiReviewState==AIAnalysisRealmStore.pendingState)
                }
            return (people,Array(assigned))
        })
        editor.isolatedDialogueReviewActions=actions
        editor.isolatedDialogueReviewRefresh={[weak editor] in editor?.refreshIsolatedPreview()}
        return editor
    }
    var isolatedPreviewSpokenLabels: [String] {
        guard isIsolatedPreview, isViewLoaded else { return [] }
        return quoteElements.compactMap(\.accessibilityLabel)
    }
    func refreshIsolatedPreview() {
        guard isolatedSource != nil,isViewLoaded else{return}
        savePosition();preparePage()
    }
    #endif
    var batchReviewContext:AIBatchPageReviewContext?
    var onCloseBatchReview:(()->Void)?
    private var isEditableIsolatedTrial: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return isIsolatedPreview && isolatedTrialAssignment != nil
        #else
        return false
        #endif
    }
    fileprivate var isIsolatedCastTrial:Bool {
        #if DEBUG && targetEnvironment(simulator)
        return isIsolatedPreview && isolatedMergeActions != nil
        #else
        return false
        #endif
    }
    private var isIsolatedPreview:Bool {
        #if DEBUG && targetEnvironment(simulator)
        return isolatedSource != nil
        #else
        return false
        #endif
    }
    private var batchDraft:AIBatchDraft?
    private var batchMode:Bool{batchReviewContext != nil}
    fileprivate let documentView = ManualDialogueTextView()
    private struct Person: Equatable { let id: String; let name: String; let speakerID: String; let aliasesJSON: String; let avatar: ManualDialogueAvatarStyle?; var pending = false }
    private struct Assignment: Equatable { let id: String; let range: NSRange; let hash: String; let kind: String; let personID: String; let speakerID: String; var pending = false }
    private var document: ManualDialogueEditorDocument?
    private var candidates: [ManualDialogueCandidate] { document?.candidates ?? [] }
    private var contentHash: String { document?.hash ?? "" }
    private var people: [Person] = []
    private var voices: [(String, SpeakerSetting)] = []
    private var voiceLabels:[String:String]=[:]
    private var activeByRange: [NSRange: Assignment] = [:]
    private var stale: [Assignment] = []
    private var selected = Set<Int>()
    private var lastChapter = 1
    private let preview = SpeakerAuditionSession()
    private var tokens: [NotificationToken] = []
    private var userImageToken:NSObjectProtocol?
    private var batchLeaseToken:NSObjectProtocol?
    private var toolbarWasHidden = true
    private var capturedToolbarState = false
    private let previousButton = UIButton(type: .system)
    private let assignButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let actionBar = UIStackView()
    private let aiConfirmButton = UIButton(type: .system)
    private var aiConfirmHeight: NSLayoutConstraint?
    private let batchBar=UIStackView()
    private let batchAdoptButton=UIButton(type:.system)
    private let batchResumeButton=UIButton(type:.system)
    private let batchSummaryButton=UIButton(type:.system)
    private var batchBarHeight:NSLayoutConstraint?
    private let ordinaryBatchStore=AIBatchReviewStore()
    private let ordinaryBatchOwner=UUID()
    private var ordinaryBatchDraft:AIBatchDraft?
    private var ownsOrdinaryBatch=false
    private var documentDisplaysBatch=false
    private var ordinaryBatchStatus=""
    #if DEBUG && targetEnvironment(simulator)
    private var batchFixtureStore:AIConnectionStore?
    private var batchFixtureCompatible:AICompatibleConnection?
    #endif
    private var restoreOnAppearance = false
    private var aiReview: AISavedDialogueReview?
    private var withheldAIRanges: [NSRange: String] = [:]
    private var aiRanges: [NSRange: (id:String, person:String)] = [:]
    private let aiReviews = AIDialogueReviewStore()
    private let selectionOutline = CAShapeLayer()
    private let invalidOutline = CAShapeLayer()
    private var peopleByID: [String: Person] = [:]
    private var voiceIDs = Set<String>()
    private var colorSlots: [String: Int] = [:]
    private var preparation = UUID()
    private var quoteElements: [ManualDialogueQuoteElement] = []
    private var narrativeElements: [NSRange: UIAccessibilityElement] = [:]
    private var gutterButtons: [ManualDialogueGutterButton] = []
    private var projection: DialogueDisplayProjection?
    private var visibleAccessibilityLayout: [String] = []
    private var restoreBarAppearance: (() -> Void)?
    private var readerColorDiagnostics: (UIColor?, UIColor?) = (nil, nil)
    private var updatingGutter = false
    private var metadataChanged: (() -> Void)?
    private let clearButton = UIButton(type: .system)
    private let reselectButton = UIButton(type: .system)
    private var baseAttributes: [NSAttributedString.Key: Any] = [:]
    private var displaySignature = ""
    private var foreground = UIColor.label
    private var ruleReady = false
    private var offeredRuleChoice = false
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
        documentView.textContainerInset = UIEdgeInsets(top: 16, left: 12, bottom: 32, right: 12)
        documentView.alwaysBounceVertical = true
        documentView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(documentView)
        clearButton.setTitle(NSLocalizedString("IrodoriL10n_Deselect_all", value: "Deselect all", comment: "Irodori and AI interface"), for: .normal)
        clearButton.accessibilityIdentifier = "ManualDialogueClearSelection"
        clearButton.accessibilityHint = NSLocalizedString("IrodoriL10n_Saved_assignments_will_not_change", value: "Saved assignments will not change", comment: "Irodori and AI interface")
        clearButton.addTarget(self, action: #selector(clearSelection), for: .touchUpInside)
        reselectButton.setTitle(NSLocalizedString("Dialogue_Reselect", value: "Reselect previous", comment: ""), for: .normal)
        reselectButton.accessibilityIdentifier = "ManualDialogueReselectRecent"
        reselectButton.accessibilityHint = NSLocalizedString("IrodoriL10n_Restore_only_the_selection_most_recently_saved_on_this_page_Assignme", value: "Restore the most recently saved selection on this page. Assignments will not change.", comment: "Irodori and AI interface")
        reselectButton.addAction(UIAction { [weak self] _ in self?.reselectRecentTargets() }, for: .touchUpInside)
        let selectionBar = UIStackView(arrangedSubviews: [clearButton, reselectButton])
        selectionBar.axis = .horizontal
        selectionBar.distribution = .fillEqually
        selectionBar.backgroundColor = .secondarySystemBackground
        selectionBar.translatesAutoresizingMaskIntoConstraints = false
        for button in [clearButton, reselectButton] {
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.7
        }
        view.addSubview(selectionBar)
        aiConfirmButton.translatesAutoresizingMaskIntoConstraints = false
        aiConfirmButton.accessibilityIdentifier = "ManualDialogueConfirmAI"
        aiConfirmButton.addTarget(self, action:#selector(confirmAICandidates),for:.touchUpInside)
        view.addSubview(aiConfirmButton)
        aiConfirmHeight = aiConfirmButton.heightAnchor.constraint(equalToConstant:0)
        aiConfirmHeight?.isActive = true
        aiConfirmButton.isHidden = true
        batchBar.axis = .horizontal;batchBar.distribution = .fillEqually
        batchBar.backgroundColor = .secondarySystemBackground
        batchBar.translatesAutoresizingMaskIntoConstraints=false;view.addSubview(batchBar)
        for (button,key,title,action) in [(batchAdoptButton,"Adopt","Adopt completed pages",#selector(adoptOrdinaryBatch)),(batchResumeButton,"Resume","Resume batch",#selector(resumeOrdinaryBatch)),(batchSummaryButton,"Summary","Summary",#selector(summaryOrdinaryBatch))] {
            button.setTitle(NSLocalizedString("AIBatch_Ordinary"+key,value:title,comment:""),for:.normal)
            button.titleLabel?.adjustsFontSizeToFitWidth=true;button.titleLabel?.minimumScaleFactor=0.8
            button.accessibilityIdentifier="ManualDialogueBatch"+key;button.addTarget(self,action:action,for:.touchUpInside)
            batchBar.addArrangedSubview(button)
        }
        batchBarHeight=batchBar.heightAnchor.constraint(equalToConstant:0);batchBarHeight?.isActive=true;batchBar.isHidden=true
        actionBar.axis = .horizontal; actionBar.distribution = .fillEqually; actionBar.spacing = 4
        actionBar.backgroundColor = .secondarySystemBackground
        clearButton.backgroundColor = .secondarySystemBackground
        for (button, title, action) in [(previousButton, NSLocalizedString("IrodoriL10n_Previous_page", value: "Previous page", comment: "Irodori and AI interface"), #selector(previousPage)), (assignButton, NSLocalizedString("IrodoriL10n_Assign_0", value: "Assign (0)", comment: "Irodori and AI interface"), #selector(assignSelected)), (nextButton, NSLocalizedString("IrodoriL10n_Next_page", value: "Next page", comment: "Irodori and AI interface"), #selector(nextPage))] {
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
            documentView.bottomAnchor.constraint(equalTo: aiConfirmButton.topAnchor),
            aiConfirmButton.bottomAnchor.constraint(equalTo: batchBar.topAnchor),
            batchBar.leadingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.leadingAnchor),
            batchBar.trailingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.trailingAnchor),
            batchBar.bottomAnchor.constraint(equalTo:selectionBar.topAnchor),
            aiConfirmButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            aiConfirmButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            selectionBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            selectionBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            selectionBar.heightAnchor.constraint(equalToConstant: 44), selectionBar.bottomAnchor.constraint(equalTo: actionBar.topAnchor),
            actionBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor), actionBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor), actionBar.heightAnchor.constraint(equalToConstant: 48)])
        let peopleItem = UIBarButtonItem(title: NSLocalizedString("IrodoriL10n_Characters_and_voices", value: "Characters and voices", comment: "Irodori and AI interface"), style: .plain, target: self, action: #selector(openPeople))
        let aiItem=UIBarButtonItem(title:"AI",style:.plain,target:self,action:#selector(openAIAttribution))
        aiItem.accessibilityLabel=NSLocalizedString("IrodoriL10n_Ask_AI_to_infer_dialogue_speakers", value: "Ask AI to infer dialogue speakers", comment: "Irodori and AI interface");aiItem.accessibilityIdentifier="ManualDialogueAI"
        peopleItem.accessibilityIdentifier="ManualDialoguePeople"
        navigationItem.rightBarButtonItems = isIsolatedPreview ? [] : batchMode ? [peopleItem] : [peopleItem, aiItem]
        #if DEBUG && targetEnvironment(simulator)
        if isIsolatedPreview {
            var items = isIsolatedCastTrial ? [peopleItem] : []
            if let entry=isolatedOfflineBatchEntry {
                items.append(UIBarButtonItem(title:"Offline AI",primaryAction:UIAction{_ in entry()}))
            }
            navigationItem.rightBarButtonItems=items
        }
        #endif
        if batchMode{let done=UIBarButtonItem(title:NSLocalizedString("AIBatch_ReviewDone",value:"Done",comment:""),style:.done,target:self,action:#selector(closeBatchReview));done.accessibilityIdentifier="AIBatchReviewDone";navigationItem.leftBarButtonItem=done}
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapDocument(_:)))
        tap.delegate = self; documentView.addGestureRecognizer(tap)
        documentView.didLayout = { [weak self] in self?.updateGutter() }
        if isIsolatedPreview {preparePage();return}
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        userImageToken=NotificationCenter.default.addObserver(forName:ManualDialogueUserImageStore.changed,object:nil,queue:.main){[weak self] _ in self?.refreshMetadata(force:true)}
        batchLeaseToken=NotificationCenter.default.addObserver(forName:AIBatchReviewStore.leaseReleased,object:nil,queue:.main){[weak self] note in
            guard let self,(note.object as? String)==self.novelID,self.navigationController?.topViewController === self,
                  !self.ownsOrdinaryBatch,#available(iOS 16,*),self.onCloseBatchReview==nil else{return}
            if self.refreshOrdinaryBatch(){self.preparePage()}
        }
        RestartObservers()
    }
    deinit { if !isIsolatedPreview {RealmObserverHandler.shared.RemoveDelegate(delegate: self)};if let userImageToken{NotificationCenter.default.removeObserver(userImageToken)};if let batchLeaseToken{NotificationCenter.default.removeObserver(batchLeaseToken)} }
    func StopObservers() { tokens.removeAll(); preparation = UUID() }
    func RestartObservers() {
        StopObservers()
        preparePage()
        if batchMode || isIsolatedPreview{return}
        RealmUtil.RealmBlock { realm in
            tokens = [DialogueRuleStore.observe(realm: realm, novelID: novelID) { [weak self] in
                // Initial resolution writes during preparation. Its result is
                // checked against the latest rule before committing the document.
                guard let self, !self.loading else { return }
                self.savePosition(); self.preparePage()
            }, realm.objects(RealmManualDialoguePerson.self).filter("novelID = %@", novelID).observe { [weak self] change in
                if case .update = change { self?.refreshMetadata() }
            }, realm.objects(RealmManualDialogueAssignment.self).filter("novelID = %@", novelID).observe { [weak self] change in
                if case .update = change { self?.refreshMetadata() }
            }, realm.objects(RealmManualDialogueChapterAssignments.self).filter("novelID = %@", novelID).observe { [weak self] change in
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
        if !isIsolatedPreview,#available(iOS 16,*),onCloseBatchReview==nil,refreshOrdinaryBatch() {preparePage()}
        else if document != nil { refreshMetadata(); applyDisplayStyle() }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // A pushed overview can release its draft lease after viewWillAppear.
        if !isIsolatedPreview,#available(iOS 16,*),onCloseBatchReview==nil,refreshOrdinaryBatch(){preparePage()}
        guard document != nil else { return }
        let restore = restoreOnAppearance
        restoreOnAppearance = false
        if restore, let position = navigationState.pages[chapterNumber] {
            restorePosition(position)
        }
        updateGutter(); recordFeedbackGeometry(); if !isIsolatedPreview {offerRuleChoiceIfNeeded()}
    }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); savePosition(); restoreOnAppearance = true; if !isIsolatedPreview {preview.stop()}
        navigationController?.setToolbarHidden(toolbarWasHidden, animated: animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { if !isIsolatedPreview,#available(iOS 16,*){detachOrdinaryBatch()};restoreBarAppearance?(); restoreBarAppearance = nil }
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
        guard ManualDialogueUITestFixture.enabled,
              ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingFeedback") || ProcessInfo.processInfo.arguments.contains("-ManualDialogueIntegratedPalette"),
              let window = view.window else { return }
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
            let a = assignment(i), c = dialogueAppearance(i)
            let identity = avatarPerson(i).map { "person:" + $0.id } ?? colorKey(a)
            let (r,g,b) = ManualDialogueVisualStyle.components(c.fill, traits: traitCollection)
            return ["index": i, "status": status(a), "identity": identity ?? "none", "slot": identity.flatMap { colorSlots[$0] } ?? -1,
                "fill": String(format: "%.4f/%.4f/%.4f", Double(r), Double(g), Double(b)), "contrast": Double(ManualDialogueVisualStyle.contrast(c.text, c.fill, traits: traitCollection))]
        }
        view.accessibilityIdentifier = "ManualDialogueGeometry"
        if let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]), let string = String(data: data, encoding: .utf8) { view.accessibilityValue = string }
        #endif
    }
    private func preparePage() {
        #if DEBUG && targetEnvironment(simulator)
        if let isolatedSource {
            guard let page=isolatedSource.page(chapterNumber) else {
                loading=true;updateControls();documentView.text=nil
                title="Isolated preview unavailable";return
            }
            showPreparedPage(ManualDialogueEditorDocument(page.content,rule:page.rule),requestedChapter:page.chapter,lastChapter:page.last,rule:page.rule)
            return
        }
        #endif
        if #available(iOS 16,*),onCloseBatchReview==nil{_ = refreshOrdinaryBatch()}
        if let context=batchReviewContext{prepareBatchPage(context);return}
        loading = true; updateControls()
        let token = UUID(); preparation = token
        let novel = novelID, requestedChapter = chapterNumber
        title = NSLocalizedString("IrodoriL10n_Preparing_text", value: "Preparing text…", comment: "Irodori and AI interface")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var content = "", lastChapter = 1
            var rule: DialogueDetectionRule?
            RealmUtil.RealmBlock { realm in
                lastChapter = RealmNovel.SearchNovelWith(realm: realm, novelID: novel)?.lastChapterNumber ?? 1
                let page = min(max(1, requestedChapter), max(1, lastChapter))
                content = DialogueRuleStore.persistedStory(realm:realm,novelID:novel,chapter:page)?.content ?? ""
            }
            RealmUtil.RealmBlock { realm in
                if let configured = DialogueRuleStore.configured(realm: realm, novelID: novel) { rule = configured }
                else {
                    let raw = RealmNovel.SearchNovelWith(realm: realm, novelID: novel)?.dialogueDetectionRuleRaw ?? ""
                    rule = try? DialogueRuleStore.resolveInitial(realm: realm, novelID: novel, sample: raw.isEmpty ? DialogueRuleStore.sample(realm: realm, novelID: novel) : "")
                }
            }
            let document = ManualDialogueEditorDocument(content, rule: rule ?? .japanese)
            DispatchQueue.main.async {
                guard let self, self.preparation == token else { return }
                let latest: DialogueDetectionRule? = RealmUtil.RealmBlock { realm in
                    if !realm.isInWriteTransaction { realm.refresh() }
                    return DialogueRuleStore.configured(realm: realm, novelID: novel)
                }
                guard latest == rule else { self.preparePage(); return }
                self.showPreparedPage(document,requestedChapter:requestedChapter,lastChapter:lastChapter,rule:rule)
            }
        }
    }
    private func showPreparedPage(_ document:ManualDialogueEditorDocument,requestedChapter:Int,lastChapter:Int,rule:DialogueDetectionRule?) {
        self.preparationCount += 1
        self.lastChapter = max(1, lastChapter); self.chapterNumber = min(max(1, requestedChapter), self.lastChapter)
        self.ruleReady = rule != nil
        self.documentDisplaysBatch=false
        self.document = document
        _ = self.navigationState.recentIndices(chapter: self.chapterNumber, document: document)
        let saved = self.navigationState.pages[self.chapterNumber]
        self.selected = saved?.hash == document.selectionIdentity ? saved!.selected.filter { document.candidates.indices.contains($0) } : []
        let projection = DialogueDisplayProjection(document)
        self.projection = projection
        self.documentView.text = projection.text
        self.activeByRange.removeAll()
        self.quoteElements = document.candidates.indices.map { ManualDialogueQuoteElement(editor: self, index: $0) }
        self.loading = false; self.displaySignature = ""
        self.setupAccessibility(); self.applyDisplayStyle(); self.refreshMetadata(force: true)
        self.title = String(format: NSLocalizedString("IrodoriL10n_Characters_and_dialogue", value: "Characters and dialogue %@/%@", comment: "Irodori and AI interface"), String(describing: self.chapterNumber), String(describing: self.lastChapter))
        self.restorePosition(saved?.hash == document.selectionIdentity ? saved : nil)
        #if DEBUG && targetEnvironment(simulator)
        if !self.isIsolatedPreview,ManualDialogueUITestFixture.enabled, ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingBottom"), let last = self.projection?.quotes.last {
            self.documentView.layoutManager.ensureLayout(for: self.documentView.textContainer)
            self.documentView.scrollRangeToVisible(last); self.documentView.layoutIfNeeded()
            let bottom = max(-self.documentView.adjustedContentInset.top, self.documentView.contentSize.height - self.documentView.bounds.height + self.documentView.adjustedContentInset.bottom)
            self.documentView.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        }
        #endif
        self.recordFeedbackGeometry(); if !self.isIsolatedPreview { self.offerRuleChoiceIfNeeded() }
    }
    @objc private func closeBatchReview(){onCloseBatchReview?()}
    private func prepareBatchPage(_ context:AIBatchPageReviewContext){
        loading=true;updateControls()
        do {
            let draft=try context.current();guard let page=draft.pages.first(where:{$0.chapter==chapterNumber && draft.isReviewable($0)}),let rule=DialogueDetectionRule(rawValue:draft.ruleIdentity) else{throw AIAnalysisError.stale}
            batchDraft=draft;let value=ManualDialogueEditorDocument(page.source.content,rule:rule)
            guard value.hash==page.source.hash,value.candidates.map(\.range)==page.source.quotes.map(\.range) else{throw AIAnalysisError.stale}
            documentDisplaysBatch=true;document=value;lastChapter=context.lastChapter;ruleReady=true;selected=[];activeByRange.removeAll()
            let projected=DialogueDisplayProjection(value);projection=projected;documentView.text=projected.text
            quoteElements=value.candidates.indices.map{ManualDialogueQuoteElement(editor:self,index:$0)}
            loading=false;displaySignature="";setupAccessibility();applyDisplayStyle();refreshMetadata(force:true)
            title=String(format:NSLocalizedString("IrodoriL10n_Characters_and_dialogue",value:"Characters and dialogue %@/%@",comment:""),String(chapterNumber),String(lastChapter))
            navigationItem.prompt=NSLocalizedString("AIBatch_ReviewDraft",value:"AI draft — not applied",comment:"")
            if onCloseBatchReview != nil {navigationItem.leftBarButtonItem?.title=String(format:NSLocalizedString("AIBatch_ReviewList",value:"Draft: %d pages",comment:""),draft.completedPages)}
            restorePosition(navigationState.pages[chapterNumber]);updateControls()
        }catch{loading=false;ruleReady=false;updateControls();maintenanceError(error)}
    }
    private func refreshMetadata(force: Bool = false) {
        guard let document else { return }
        if let context=batchReviewContext{
            do{batchDraft=try context.current();ruleReady=true;navigationItem.prompt=NSLocalizedString("AIBatch_ReviewDraft",value:"AI draft — not applied",comment:"")}
            catch{ruleReady=false;selected=[];aiRanges=[:];withheldAIRanges=[:];navigationItem.prompt=NSLocalizedString("AIBatch_ReviewStale",value:"Text or settings changed — editing unavailable",comment:"");patch(Set(candidates.indices));updateControls();return}
        }
        let oldPeople = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        let oldVoiceIDs = Set(voices.map { $0.0 }),oldVoiceLabels=voiceLabels
        let old = activeByRange
        var saved: [Assignment] = []
        var colorKeys = Set<String>()
        #if DEBUG && targetEnvironment(simulator)
        if let isolatedSource {
            (people,saved)=isolatedSource.metadata(chapterNumber)
            peopleByID=Dictionary(uniqueKeysWithValues:people.map{($0.id,$0)})
            voices=[];voiceLabels=isolatedMergeActions?.voiceLabels() ?? [:];voiceIDs=Set(voiceLabels.keys)
            colorKeys=Set(saved.compactMap{colorKey($0)})
        }
        #endif
        if !isIsolatedPreview {RealmUtil.RealmBlock { realm in
            people = realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND novelID = %@ AND aiReviewState != %@", novelID, AIAnalysisRealmStore.rejectedState)
                .map { Person(id: $0.id, name: $0.name, speakerID: $0.speakerID, aliasesJSON: $0.aliasesJSON, avatar: ManualDialogueAvatarStyle.decode($0.avatarStyleJSON), pending:$0.aiReviewState==AIAnalysisRealmStore.pendingState) }.sorted { $0.name < $1.name }
            if let draft=batchDraft{people += draft.visibleNewPeople.filter{draft.isAccepted($0.id)}.map{Person(id:$0.id,name:draft.provisionalName($0),speakerID:draft.provisionalVoice($0),aliasesJSON:"[]",avatar:draft.provisionalAvatar($0))};people.sort{$0.name<$1.name}}
            voiceLabels=RealmSpeakerSetting.selectionLabels(realm:realm)
            voices = realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false")
                .filter { $0.type != "IRODORI" || UUID(uuidString: $0.voiceIdentifier) != nil }
                .sorted(by:RealmSpeakerSetting.displayPrecedes).map { ($0.name, SpeakerSetting(from: $0)) }
            peopleByID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) }); voiceIDs = Set(voices.map { $0.0 })
            let references=FixedChapterDialogueAssignments.rows(realm,novelID:novelID)
                .filter{ManualDialogueStore.includesAssignment($0,realm:realm)}
            colorKeys=Set(references.compactMap{ row -> String? in
                switch row.kind {
                case "person" where !row.personID.isEmpty:return "person:"+row.personID
                case "speaker" where !row.speakerID.isEmpty:return "speaker:"+row.speakerID
                default:return nil
                }
            })
            saved=references.filter{$0.chapterNumber==chapterNumber}
                .sorted{$0.updatedDate>$1.updatedDate}
                .map { Assignment(id: $0.id, range: NSRange(location: $0.location, length: $0.length), hash: $0.contentHash, kind: $0.kind, personID: $0.personID, speakerID: $0.speakerID, pending:$0.aiReviewState==AIAnalysisRealmStore.pendingState) }
        }
        }
        if let active = preview.activeID, active.hasPrefix("person:"), !people.contains(where: { "person:" + $0.id == active }) { preview.stop() }
        activeByRange.removeAll(); stale.removeAll()
        for a in saved {
            if a.hash == document.hash && document.indexByRange[a.range] != nil {
                if activeByRange[a.range] == nil { activeByRange[a.range] = a }
            } else { stale.append(a) }
        }
        let newPeople = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        let changedPeople = Set(oldPeople.keys).union(newPeople.keys).filter { oldPeople[$0] != newPeople[$0] }
        let changedVoices = oldVoiceIDs.symmetricDifference(voiceIDs).union(Set(oldVoiceLabels.keys).union(voiceLabels.keys).filter {oldVoiceLabels[$0] != voiceLabels[$0]})
        // A local, append-only UI ledger. Removing or changing assignments never reallocates an identity.
        let preferenceKey = ManualDialogueVisualStyle.colorPreferenceKey(novelID: novelID)
        let previousSlots = isIsolatedPreview ? colorSlots : UserDefaults.standard.dictionary(forKey: preferenceKey) as? [String: Int] ?? [:]
        let seeded = ManualDialogueVisualStyle.slots(keys: colorKeys, preserving: previousSlots)
        let newSlots = ManualDialogueVisualStyle.slots(keys: Set(people.map { "person:" + $0.id }), preserving: seeded)
        if !isIsolatedPreview,!batchMode,newSlots != previousSlots { UserDefaults.standard.set(newSlots, forKey: preferenceKey) }
        let changedColorKeys = Set(colorSlots.keys).union(newSlots.keys).filter { colorSlots[$0] != newSlots[$0] }
        colorSlots = newSlots
        var changed = Set<Int>()
        for range in Set(old.keys).union(activeByRange.keys) {
            let a = activeByRange[range]
            if force || old[range] != a || a.map({ changedPeople.contains($0.personID) || changedVoices.contains($0.speakerID) || changedVoices.contains(newPeople[$0.personID]?.speakerID ?? "") || changedColorKeys.contains(colorKey($0) ?? "") }) == true {
                if let i = document.indexByRange[range] { changed.insert(i) }
            }
        }
        let oldCandidates = aiRanges
        let oldWithheld = withheldAIRanges
        let oldAlternatives = aiReview?.alternatives
        let oldConflicts = aiReview?.result.competingSpeakers
        let previousCandidates = Set(oldCandidates.keys).union(oldWithheld.keys)
        if !isIsolatedPreview {reloadAICandidates()}
        for range in previousCandidates.union(aiRanges.keys).union(withheldAIRanges.keys) {
            let oldCandidate = oldCandidates[range], newCandidate = aiRanges[range]
            if oldCandidate?.id != newCandidate?.id || oldCandidate?.person != newCandidate?.person
                || oldWithheld[range] != withheldAIRanges[range] || oldAlternatives != aiReview?.alternatives || oldConflicts != aiReview?.result.competingSpeakers
                || newCandidate.map({ changedPeople.contains($0.person) || changedColorKeys.contains("person:" + $0.person) }) == true {
                if let index = document.indexByRange[range] { changed.insert(index) }
            }
        }
        if force { changed.formUnion(candidates.indices) }
        let anchor = !changed.isEmpty && !documentView.isTracking && !documentView.isDecelerating ? capturePosition() : nil
        patch(changed); updateControls()
        if let anchor { restorePosition(anchor) }
        metadataChanged?()
    }
    private func applyDisplayStyle() {
        guard document != nil else { return }
        var font = UIFont.systemFont(ofSize: 18), spacing: CGFloat = 2
        let bg = UIColor.systemBackground, fg = UIColor.label
        if !isIsolatedPreview {RealmUtil.RealmBlock { realm in
            if let global = RealmGlobalState.GetInstanceWith(realm: realm) {
                if let settings = global.defaultDisplaySettingWith(realm: realm) { font = settings.font; spacing = settings.lineSpacingDisplayValue }
                #if DEBUG && targetEnvironment(simulator)
                if ManualDialogueUITestFixture.enabled { readerColorDiagnostics = (global.backgroundColor, global.foregroundColor) }
                #endif
            }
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
        guard let a else { return NSLocalizedString("IrodoriL10n_Unassigned_use_existing_settings", value: "Unassigned (use existing settings)", comment: "Irodori and AI interface") }
        switch a.kind {
        case "normal": return NSLocalizedString("IrodoriL10n_Default_dialogue_voice_explicit", value: "Default dialogue voice (explicit)", comment: "Irodori and AI interface")
        case "person":
            guard let p = peopleByID[a.personID] else { return NSLocalizedString("IrodoriL10n_No_character_review_required", value: "No character — review required", comment: "Irodori and AI interface") }
            return String(format: NSLocalizedString("IrodoriL10n_Character_4f5b1f", value: "Character: %@ / %@", comment: "Irodori and AI interface"), String(describing: p.name), String(describing: voiceLabel(p.speakerID)))
        case "speaker": return String(format: NSLocalizedString("IrodoriL10n_Speaker", value: "Speaker: %@", comment: "Irodori and AI interface"), String(describing: voiceLabel(a.speakerID)))
        default: return NSLocalizedString("IrodoriL10n_Review_required", value: "Review required", comment: "Irodori and AI interface")
        }
    }
    private func shortLabel(_ a: Assignment?) -> String {
        guard let a else { return NSLocalizedString("IrodoriL10n_Unassigned_70a774", value: "Unassigned", comment: "Irodori and AI interface") }
        if a.kind == "normal" { return NSLocalizedString("IrodoriL10n_Default_dialogue", value: "Default dialogue", comment: "Irodori and AI interface") }
        if a.kind == "person" { return peopleByID[a.personID]?.name ?? NSLocalizedString("IrodoriL10n_No_character", value: "No character", comment: "Irodori and AI interface") }
        return String(format: NSLocalizedString("IrodoriL10n_Voice", value: "Voice: %@", comment: "Irodori and AI interface"), String(describing: voiceLabel(a.speakerID)))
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
        voiceIDs.contains(id) ? (voiceLabels[id] ?? NSLocalizedString("IrodoriL10n_Not_set", value: "Not set", comment: "Irodori and AI interface")) : NSLocalizedString("IrodoriL10n_Not_set_deleted_or_not_Irodori_review_required", value: "Not set, deleted, or not Irodori (review required)", comment: "Irodori and AI interface")
    }
    private var avatarSize: CGFloat {
        let lineHeight = (baseAttributes[.font] as? UIFont)?.lineHeight ?? 22
        let lineSpacing = (baseAttributes[.paragraphStyle] as? NSParagraphStyle)?.lineSpacing ?? 0
        return ceil(2 * lineHeight + lineSpacing)
    }
    private func avatarPerson(_ index: Int) -> Person? {
        guard let id = assignment(index)?.personID ?? aiRanges[candidates[index].range]?.person else { return nil }
        return peopleByID[id]
    }
    private func avatarImage(_ index: Int) -> UIImage? {
        guard let person = avatarPerson(index) else { return nil }
        return ManualDialogueAvatar.image(personID: person.id, style: person.avatar)
    }
    private func dialogueAppearance(_ index: Int) -> (fill: UIColor, text: UIColor) {
        if let person = avatarPerson(index) {
            return ManualDialogueVisualStyle.colors(slot: colorSlots["person:" + person.id],
                status: "assigned", background: documentView.backgroundColor ?? .systemBackground,
                foreground: foreground, traits: traitCollection)
        }
        return appearance(assignment(index))
    }
    private func patch(_ indices: Set<Int>) {
        guard !indices.isEmpty else { return }
        documentView.textStorage.beginEditing()
        for index in indices where candidates.indices.contains(index) {
            let a = assignment(index), range = projection?.quotes[index] ?? candidates[index].range
            var attributes = baseAttributes
            if avatarImage(index) != nil,
               let paragraph = (attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle {
                paragraph.firstLineHeadIndent = avatarSize + 6
                attributes[.paragraphStyle] = paragraph
            }
            let colors = dialogueAppearance(index)
            attributes[.backgroundColor] = colors.fill
            attributes[.foregroundColor] = colors.text
            if selected.contains(index) {
                attributes[.underlineStyle] = NSUnderlineStyle.double.rawValue
                attributes[.underlineColor] = foreground
            }
            documentView.textStorage.setAttributes(attributes, range: range)
            attributePatchCount += 1
            let element = quoteElements[index]
            let number = String(format: NSLocalizedString("Dialogue_AccessibilityNumber", value: "Dialogue %d", comment: ""), index + 1)
            let details = String(format: NSLocalizedString("IrodoriL10n_Text_3592cf", value: "%@. %@. %@", comment: "Irodori and AI interface"), String(describing: candidateBadge(index) ?? label(a)), String(describing: candidates[index].text), String(describing: selected.contains(index) ? NSLocalizedString("IrodoriL10n_Selected", value: "Selected", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Not_selected", value: "Not selected", comment: "Irodori and AI interface")))
            element.accessibilityLabel = number + "。 " + details
            element.accessibilityTraits = batchMode && !canEditBatch(index) ? .staticText : selected.contains(index) ? [.button, .selected] : .button
            element.accessibilityHint = competingPeople(index).count > 1
                ? NSLocalizedString("Dialogue_ConflictHint", value: "Double-tap to choose a candidate or toggle selection.", comment: "")
                : NSLocalizedString("IrodoriL10n_Double_tap_to_toggle_selection_Use_the_assign_button_to_change_selec", value: "Double-tap to toggle selection. Use the assign button to change selected items together.", comment: "Irodori and AI interface")
            let toggleTitle = selected.contains(index)
                ? NSLocalizedString("Dialogue_DeselectLine", value: "Deselect dialogue", comment: "")
                : NSLocalizedString("Dialogue_SelectLine", value: "Select dialogue", comment: "")
            var actions = [
                UIAccessibilityCustomAction(name: toggleTitle) { [weak self] _ in
                    self?.toggle(index); return self != nil
                },
                UIAccessibilityCustomAction(name: NSLocalizedString("Dialogue_AccessibilityAssignSelected", value: "Select this dialogue and assign selected dialogues", comment: "")) { [weak self] _ in
                    guard let self else { return false }; self.selectForAction(index); self.assignSelected(); return true
                }]
            if isIsolatedPreview && !isEditableIsolatedTrial {actions.removeLast()}
            if a != nil && !batchMode && !isIsolatedPreview {
                actions.append(UIAccessibilityCustomAction(name: NSLocalizedString("IrodoriL10n_Clear_saved_assignment", value: "Clear saved assignment", comment: "Irodori and AI interface")) { [weak self] _ in
                    guard let self else { return false }; self.confirmClearAssignment(index); return true
                })
            }
            #if DEBUG && targetEnvironment(simulator)
            if isolatedReviewTarget(index) != nil {
                actions.append(UIAccessibilityCustomAction(name:NSLocalizedString("Dialogue_AIReview",value:"Review AI assignment",comment:"")){[weak self] _ in
                    guard let self else{return false}
                    return self.openIsolatedDialogueReview(index)
                })
            }
            #endif
            if batchMode && !canEditBatch(index){actions=[];element.accessibilityHint=nil}
            element.accessibilityCustomActions = actions
        }
        documentView.textStorage.endEditing()
        updateGutter()
    }
    private func setupAccessibility() {
        documentView.isAccessibilityElement = false
        narrativeElements.removeAll()
        visibleAccessibilityLayout = []
        documentView.accessibilityElements = []
    }
    private func selectForAction(_ index: Int) {
        guard !batchMode || canEditBatch(index) else{return}
        selected.insert(index); patch([index]); updateControls()
    }
    private func canEditBatch(_ index:Int)->Bool{
        guard ruleReady,candidates.indices.contains(index),assignment(index)==nil,let page=batchDraft?.pages.first(where:{$0.chapter==chapterNumber && $0.dialogue != nil}) else{return false}
        return !page.source.protects(candidates[index].range)
    }
    func toggle(_ index: Int) {
        guard !loading, candidates.indices.contains(index) else { return }
        if batchMode && !canEditBatch(index){return}
        if !selected.insert(index).inserted { selected.remove(index) }
        patch([index]); updateControls()
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: String(format: NSLocalizedString("Dialogue_AccessibilitySelectedCount", value: "%d dialogues selected", comment: ""), selected.count))
        }
    }
    @objc private func clearSelection() {
        clearSelectedDialogues(announce: true)
    }
    private func clearSelectedDialogues(announce: Bool) {
        let previous = selected; selected.removeAll(); patch(previous); updateControls()
        if announce && UIAccessibility.isVoiceOverRunning && !previous.isEmpty {
            UIAccessibility.post(notification: .announcement, argument: String(format: NSLocalizedString("Dialogue_AccessibilitySelectedCount", value: "%d dialogues selected", comment: ""), 0))
            restoreAccessibilityFocus(to: previous)
        }
    }
    private func confirmClearAssignment(_ index: Int) {
        guard !batchMode,!isIsolatedPreview else{return}
        let alert = UIAlertController(title: NSLocalizedString("IrodoriL10n_Clear_saved_assignment", value: "Clear saved assignment", comment: "Irodori and AI interface"), message: NSLocalizedString("IrodoriL10n_Return_this_dialogue_to_unassigned", value: "Return this dialogue to unassigned.", comment: "Irodori and AI interface"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Remove", value: "Remove", comment: "Irodori and AI interface"), style: .destructive) { [weak self] _ in self?.assignRanges([index], kind: nil) })
        alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"), style: .cancel)); showEditor(alert)
    }
    private func restoreAccessibilityFocus(to indices: Set<Int>) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.viewIfLoaded?.window != nil,
                  self.navigationController?.topViewController === self,
                  self.presentedViewController == nil else { return }
            let visible = self.documentView.accessibilityElements?.compactMap { $0 as? ManualDialogueQuoteElement } ?? []
            let target = visible.first { indices.contains($0.index) } ?? visible.first
            UIAccessibility.post(notification: .layoutChanged, argument: target as Any? ?? self.reselectButton)
        }
    }
    private func updateControls() {
        assignButton.setTitle(String(format: NSLocalizedString("IrodoriL10n_Assign", value: "Assign (%@)", comment: "Irodori and AI interface"), String(describing: selected.count)), for: .normal)
        assignButton.isEnabled = (!isIsolatedPreview || isEditableIsolatedTrial) && !loading && ruleReady && !selected.isEmpty && (!batchMode || batchDraft?.phases.infersSpeakers==true)
        previousButton.isEnabled = !loading && (batchMode && onCloseBatchReview != nil ? batchDraft?.pages.contains(where:{$0.chapter==chapterNumber-1 && $0.dialogue != nil})==true : chapterNumber > 1)
        nextButton.isEnabled = !loading && (batchMode && onCloseBatchReview != nil ? batchDraft?.pages.contains(where:{$0.chapter==chapterNumber+1 && $0.dialogue != nil})==true : chapterNumber < lastChapter)
        clearButton.isEnabled = !loading && !selected.isEmpty
        reselectButton.isEnabled = canReselectRecentTargets
        let confirmable = batchMode ? 0 : confirmableAIIDs.count
        aiConfirmHeight?.constant = confirmable == 0 || loading ? 0 : 44
        aiConfirmButton.isHidden = confirmable == 0 || loading
        aiConfirmButton.setTitle(String(format:NSLocalizedString("Dialogue_ConfirmAI", value:"Confirm AI candidates (%d)",comment:""),confirmable),for:.normal)
        let draft=ordinaryBatchDraft
        batchAdoptButton.isHidden = (draft?.completedPages ?? 0)==0
        batchResumeButton.isHidden = draft?.complete != false || draft?.reviewAdoptionID != nil
        batchSummaryButton.isHidden = draft==nil
        let visible = draft != nil
        batchBar.isHidden = !visible;batchBarHeight?.constant=visible ? 44:0
        recordFeedbackGeometry()
    }
    @objc private func previousPage() { if previousButton.isEnabled { savePosition(); chapterNumber -= 1; preparePage() } }
    @objc private func nextPage() { if nextButton.isEnabled { savePosition(); chapterNumber += 1; preparePage() } }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { !(touch.view is UIControl) }
    @objc private func tapDocument(_ gesture: UITapGestureRecognizer) {
        guard let document, !loading else { return }
        let point = gesture.location(in: documentView)
        let p = CGPoint(x: point.x - documentView.textContainerInset.left, y: point.y - documentView.textContainerInset.top)
        let manager = documentView.layoutManager
        let glyph = manager.glyphIndex(for: p, in: documentView.textContainer)
        guard glyph < manager.numberOfGlyphs, manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: documentView.textContainer).insetBy(dx: -1, dy: -1).contains(p) else { return }
        let character = manager.characterIndexForGlyph(at: glyph)
        guard let projection, let index = document.candidate(atUTF16:projection.sourceOffset(character)),
              NSLocationInRange(character,projection.quotes[index]) else { return }
        activateDialogue(index)
    }
    fileprivate func accessibilityFrame(_ index: Int) -> CGRect {
        guard let projection, candidates.indices.contains(index) else { return .zero }
        let manager = documentView.layoutManager
        let visible = manager.glyphRange(forBoundingRect: documentView.bounds.offsetBy(dx: -documentView.textContainerInset.left, dy: -documentView.textContainerInset.top), in: documentView.textContainer)
        let visibleChars = manager.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
        let intersection = NSIntersectionRange(projection.quotes[index], visibleChars)
        var rect = CGRect.null
        if intersection.length > 0 {
            rect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: intersection, actualCharacterRange: nil), in: documentView.textContainer)
                .offsetBy(dx: documentView.textContainerInset.left, dy: documentView.textContainerInset.top)
        }
        let heading = manager.glyphRange(forCharacterRange: NSRange(location: projection.headings[index], length: 1), actualCharacterRange: nil)
        if NSIntersectionRange(heading, visible).length > 0 {
            let line = manager.boundingRect(forGlyphRange: heading, in: documentView.textContainer)
            rect = rect.union(CGRect(x: documentView.textContainerInset.left, y: line.minY + documentView.textContainerInset.top,
                                    width: max(1, documentView.bounds.width - 24), height: (baseAttributes[.font] as? UIFont)?.lineHeight ?? 22))
        }
        let clipped = rect.intersection(documentView.bounds)
        return clipped.isNull ? .zero : documentView.convert(clipped, to: nil)
    }
    fileprivate func accessibilityActivationPoint(_ index: Int) -> CGPoint {
        guard let projection, candidates.indices.contains(index) else { return .zero }
        let manager = documentView.layoutManager
        let visible = manager.glyphRange(forBoundingRect: documentView.bounds.offsetBy(dx: -documentView.textContainerInset.left, dy: -documentView.textContainerInset.top), in: documentView.textContainer)
        let intersection = NSIntersectionRange(projection.quotes[index], manager.characterRange(forGlyphRange: visible, actualGlyphRange: nil))
        if intersection.length > 0 {
            let glyph = manager.glyphIndexForCharacter(at: intersection.location)
            let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: documentView.textContainer)
                .offsetBy(dx: documentView.textContainerInset.left, dy: documentView.textContainerInset.top).intersection(documentView.bounds)
            if !rect.isNull && rect.width > 1 {
                return documentView.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
            }
        }
        let frame = accessibilityFrame(index)
        return CGPoint(x: frame.midX, y: frame.midY)
    }
    private func updateDocumentAccessibility(_ document: ManualDialogueEditorDocument, projection: DialogueDisplayProjection,
                                             sourceStart: Int, sourceEnd: Int, indices: [Int]) {
        let original = document.content as NSString
        let end = min(sourceEnd, original.length)
        var cursor = min(sourceStart, end)
        var ranges: [NSRange: UIAccessibilityElement] = [:]
        var items: [(String, UIAccessibilityElement)] = []
        func addNarrative(until location: Int) {
            let limit = min(location, end)
            guard cursor < limit else { return }
            let range = NSRange(location: cursor, length: limit - cursor)
            let text = original.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            cursor = limit
            guard !text.isEmpty else { return }
            let element = narrativeElements[range] ?? UIAccessibilityElement(accessibilityContainer: documentView)
            element.accessibilityIdentifier = "ManualDialogueNarrative-\(range.location)"
            element.accessibilityLabel = text
            element.accessibilityTraits = .staticText
            let display = NSRange(location: projection.displayOffset(range.location), length: range.length)
            let manager = documentView.layoutManager
            let glyphs = manager.glyphRange(forCharacterRange: display, actualCharacterRange: nil)
            let rect = manager.boundingRect(forGlyphRange: glyphs, in: documentView.textContainer)
                .offsetBy(dx: documentView.textContainerInset.left, dy: documentView.textContainerInset.top)
                .intersection(documentView.bounds)
            guard !rect.isNull, !rect.isEmpty else { return }
            element.accessibilityFrameInContainerSpace = rect
            ranges[range] = element
            items.append(("n\(range.location):\(range.length)", element))
        }
        for index in indices {
            let quote = document.candidates[index].range
            addNarrative(until: quote.location)
            items.append(("q\(index)", quoteElements[index]))
            cursor = max(cursor, min(end, NSMaxRange(quote)))
        }
        addNarrative(until: end)
        narrativeElements = ranges
        let layout = items.map(\.0)
        if visibleAccessibilityLayout != layout {
            visibleAccessibilityLayout = layout
            documentView.accessibilityElements = items.map(\.1)
        }
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateGutter(); recordFeedbackGeometry() }
    private func updateGutter() {
        guard !updatingGutter, let document, let projection, !loading, documentView.bounds.width > 0 else { return }
        updatingGutter = true; defer { updatingGutter = false }
        let manager = documentView.layoutManager
        let visibleRect = documentView.bounds.offsetBy(dx: -documentView.textContainerInset.left, dy: -documentView.textContainerInset.top)
        let glyphs = manager.glyphRange(forBoundingRect: visibleRect, in: documentView.textContainer)
        let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let sourceStart = projection.sourceOffset(chars.location)
        let sourceEnd = projection.sourceOffset(NSMaxRange(chars))
        let visibleIndices = Array(document.indices(intersecting:NSRange(location:sourceStart,length:max(1,sourceEnd-sourceStart))))
        let headingRect = visibleRect.insetBy(dx: 0, dy: -avatarSize)
        let headingGlyphs = manager.glyphRange(forBoundingRect: headingRect, in: documentView.textContainer)
        let headingChars = manager.characterRange(forGlyphRange: headingGlyphs, actualGlyphRange: nil)
        let headingStart = projection.sourceOffset(headingChars.location)
        let headingEnd = projection.sourceOffset(NSMaxRange(headingChars))
        let headingIndices = document.indices(intersecting: NSRange(location: headingStart, length: max(1, headingEnd - headingStart)))
        let groups: [(CGFloat,[Int])] = headingIndices.compactMap { index in
            let offset = projection.headings[index]
            guard offset >= headingChars.location, offset < NSMaxRange(headingChars) else { return nil }
            let rect = manager.boundingRect(forGlyphRange:manager.glyphRange(forCharacterRange:NSRange(location:offset,length:1),actualCharacterRange:nil),in:documentView.textContainer)
            let height = avatarImage(index) == nil ? (baseAttributes[.font] as? UIFont)?.lineHeight ?? 22 : avatarSize
            guard rect.minY + height > visibleRect.minY, rect.minY < visibleRect.maxY else { return nil }
            return (rect.minY + documentView.textContainerInset.top,[index])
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
                let name = a == nil ? NSLocalizedString("IrodoriL10n_Unassigned_5f68ea", value: "Unassigned", comment: "Irodori and AI interface") : (status(a) == "invalid" ? "⚠ " : "") + shortLabel(a)
                return (index + 1, candidateBadge(index) ?? name, selected.contains(index))
            }
            let index = indices[0]
            let colors = dialogueAppearance(index)
            let hasConflict = competingPeople(index).count > 1
            let lineHeight = (baseAttributes[.font] as? UIFont)?.lineHeight ?? 22
            button.setAvatar(avatarImage(index), size: avatarSize, custom: avatarPerson(index)?.avatar != nil, textColor: colors.text)

            button.setLines(entries.map { entry in
                (entry.selected ? "✓ " : "") + "#\(entry.number) " + entry.name
            }, conflictColor: hasConflict ? ManualDialogueVisualStyle.conflictText(on: colors.fill, traits: traitCollection) : nil, lineHeight: lineHeight)
            button.accessibilityIdentifier = "ManualDialogueGutter-\(indices[0])"
            button.backgroundColor = colors.fill
            // The real button still handles sighted taps; the quote element represents
            // the heading, icon, and text together for assistive technologies.
            button.isAccessibilityElement = false
            button.accessibilityElementsHidden = true
            button.frame = CGRect(x:documentView.textContainerInset.left,y:y,width:max(1,documentView.bounds.width-24),height:lineHeight)
            button.addAction(UIAction(title: "", identifier: UIAction.Identifier("quote")) { [weak self] _ in
                guard let self else { return }
                self.activateDialogue(index)
            }, for: .touchUpInside)
        }
        let accessibleIndices = Set(visibleIndices).union(groups.flatMap(\.1)).sorted()
        updateDocumentAccessibility(document, projection: projection, sourceStart: sourceStart, sourceEnd: sourceEnd, indices: accessibleIndices)
        // Viewport-only paths: neither font metrics nor the original text storage are changed.
        let path = UIBezierPath(), invalidPath = UIBezierPath()
        for index in visibleIndices {
            let isSelected = selected.contains(index), isInvalid = status(assignment(index)) == "invalid"
            guard isSelected || isInvalid else { continue }
            let range = NSIntersectionRange(projection.quotes[index], chars)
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
    #if DEBUG && targetEnvironment(simulator)
    private func isolatedReviewTarget(_ index:Int)->AIReviewCloudBoundary.IsolatedBootstrapGate.DialogueReviewTarget? {
        guard !batchMode,!loading,let bridge=isolatedDialogueReviewActions,isolatedDialogueReviewRefresh != nil,candidates.indices.contains(index),
              let row=assignment(index),row.pending else{return nil}
        let target=AIReviewCloudBoundary.IsolatedBootstrapGate.DialogueReviewTarget(
            novelID:novelID,chapter:chapterNumber,contentHash:contentHash,range:candidates[index].range,rowID:row.id)
        return bridge.isAvailable(target) ? target:nil
    }

    @discardableResult
    private func openIsolatedDialogueReview(_ index:Int)->Bool {
        guard let target=isolatedReviewTarget(index),let bridge=isolatedDialogueReviewActions else{return false}
        let alert=UIAlertController(title:NSLocalizedString("Dialogue_AIReview",value:"Review AI assignment",comment:""),
                                    message:candidates[index].text,preferredStyle:.alert)
        func action(_ title:String,_ style:UIAlertAction.Style,accept:Bool)->UIAlertAction {
            let id=UUID()
            return UIAlertAction(title:title,style:style){[weak self] _ in
                guard let self,self.isolatedReviewTarget(index)==target else{return}
                do {
                    try bridge.perform(target,accept,id)
                    self.isolatedDialogueReviewRefresh?()
                } catch {
                    let errorAlert=UIAlertController(title:NSLocalizedString("Dialogue_AIReviewUnavailable",value:"Could not save the AI review",comment:""),
                                                     message:nil,preferredStyle:.alert)
                    errorAlert.addAction(UIAlertAction(title:NSLocalizedString("OK",comment:""),style:.cancel))
                    self.showEditor(errorAlert)
                }
            }
        }
        alert.addAction(action(NSLocalizedString("Dialogue_AIReviewConfirm",value:"Confirm assignment",comment:""),.default,accept:true))
        alert.addAction(action(NSLocalizedString("Dialogue_AIReviewReject",value:"Decline assignment",comment:""),.destructive,accept:false))
        alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""),style:.cancel))
        showEditor(alert)
        return true
    }
    #endif

    fileprivate func activateDialogue(_ index: Int) {
        guard candidates.indices.contains(index), !loading else { return }
        #if DEBUG && targetEnvironment(simulator)
        if openIsolatedDialogueReview(index) {return}
        #endif
        if competingPeople(index).count > 1 { chooseAIAlternative(index) }
        else { toggle(index) }
    }
    fileprivate var canReselectRecentTargets: Bool {
        guard !loading, let document else { return false }
        return navigationState.recentIndices(chapter: chapterNumber, document: document) != nil
    }
    fileprivate func reselectRecentTargets() {
        guard !loading, let document, let indices = navigationState.recentIndices(chapter: chapterNumber, document: document) else { return }
        let previous = selected; selected = indices
        patch(previous.union(indices)); updateControls(); savePosition()
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: String(format: NSLocalizedString("Dialogue_AccessibilitySelectedCount", value: "%d dialogues selected", comment: ""), selected.count))
        }
    }
    private func capturePosition() -> ManualDialogueEditorNavigationState.Page? {
        guard let document, documentView.textStorage.length > 0 else { return nil }
        let manager = documentView.layoutManager
        let point = CGPoint(x: 0, y: max(0, documentView.contentOffset.y - documentView.textContainerInset.top))
        let glyph = manager.glyphIndex(for: point, in: documentView.textContainer)
        guard glyph < manager.numberOfGlyphs else { return nil }
        let char = manager.characterIndexForGlyph(at: glyph)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return .init(hash: document.selectionIdentity, location: projection?.sourceOffset(char) ?? char, displayLocation: char, delta: documentView.contentOffset.y - rect.minY - documentView.textContainerInset.top, selected: selected)
    }
    private func restorePosition(_ page: ManualDialogueEditorNavigationState.Page?) {
        documentView.layoutIfNeeded()
        guard let page, page.hash == document?.selectionIdentity, page.location < (document?.content.utf16.count ?? 0) else {
            documentView.setContentOffset(CGPoint(x: 0, y: -documentView.adjustedContentInset.top), animated: false); return
        }
        let manager = documentView.layoutManager
        let offset: Int
        if let projection, let displayLocation = page.displayLocation, displayLocation < documentView.textStorage.length,
           projection.sourceOffset(displayLocation) == page.location {
            offset = displayLocation
        } else {
            offset = projection?.displayOffset(page.location) ?? page.location
        }
        manager.ensureLayout(forCharacterRange: NSRange(location:offset,length:1))
        let glyph = manager.glyphIndexForCharacter(at:offset)
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let y = rect.minY + documentView.textContainerInset.top + page.delta
        let maxY = max(-documentView.adjustedContentInset.top, documentView.contentSize.height - documentView.bounds.height + documentView.adjustedContentInset.bottom)
        documentView.setContentOffset(CGPoint(x: 0, y: min(max(-documentView.adjustedContentInset.top, y), maxY)), animated: false)
    }
    private func savePosition() {
        if let page = capturePosition() { navigationState.save(chapter: chapterNumber, page: page) }
    }
    private func offerRuleChoiceIfNeeded() {
        guard !batchMode else{return}
        guard !ruleReady, !offeredRuleChoice, !loading, document != nil,
              navigationController?.topViewController === self, viewIfLoaded?.window != nil else { return }
        let hasNovel = RealmUtil.RealmBlock { realm in RealmNovel.SearchNovelWith(realm:realm,novelID:novelID) != nil }
        guard hasNovel else { return }
        offeredRuleChoice = true; openRuleSettings()
    }
    @objc fileprivate func openRuleSettings() {
        guard !batchMode,!isIsolatedPreview else{return}
        guard let document, !loading else { return }
        var raw = ""
        RealmUtil.RealmBlock { realm in raw = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.dialogueDetectionRuleRaw ?? "" }
        let screen = ManualDialogueRuleViewController(content: document.content, current: DialogueDetectionRule(rawValue: raw)) { [weak self] rule in
            guard let self else { throw CharacterAliasError.stale }
            var error: Error?
            let saved = self.write { realm in
                do {
                    guard RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID)?.dialogueDetectionRuleRaw == raw else { throw CharacterAliasError.stale }
                    try DialogueRuleStore.set(realm: realm, novelID: self.novelID, rule: rule)
                } catch let caught { error = caught }
            }
            if let error { throw error }
            guard saved else { throw AIConnectionError.storage_failed }
            self.clearSelection(); self.navigationState.pages.removeAll(); self.navigationState.recentTargets.removeAll()
            self.preparePage()
        }
        navigationController?.pushViewController(screen, animated: true)
    }
    private func reloadAICandidates() {
        aiRanges = [:]
        withheldAIRanges = [:]
        aiReview = nil
        if batchMode {
            guard ruleReady,let draft=batchDraft,let page=draft.pages.first(where:{$0.chapter==chapterNumber && $0.dialogue != nil}),page.source.hash==contentHash else{return}
            let proposals=Dictionary(uniqueKeysWithValues:draft.effectiveQuotes(page).map{($0.id,$0)})
            for quote in page.source.quotes where !page.source.protects(quote.range) && activeByRange[quote.range]==nil {
                if let proposal=proposals[quote.id],draft.mayApply(proposal),let person=proposal.personID{aiRanges[quote.range]=(quote.id,person)}else{withheldAIRanges[quote.range]="batch-hold"}
            }
            return
        }
        guard ruleReady, let review = try? aiReviews.load(novelID,chapterNumber),
              review.snapshot.hash == contentHash,
              review.snapshot.quotes.map(\.range) == candidates.map(\.range) else { return }
        aiReview = review
        let proposals = Dictionary(uniqueKeysWithValues: review.draft.effective(review.result.quotes).map { ($0.id,$0) })
        for quote in review.snapshot.quotes where activeByRange[quote.range] == nil && !review.snapshot.protects(quote.range) {
            withheldAIRanges[quote.range] = review.result.withheldQuotes?[quote.id]
            if let person = proposals[quote.id]?.personID, peopleByID[person] != nil {
                aiRanges[quote.range] = (quote.id,person)
            }
        }
    }
    private func candidateBadge(_ index:Int) -> String? {
        let range = candidates[index].range
        if assignment(index)?.pending == true {return NSLocalizedString("AIBatch_LocalPendingBadge",value:"AI pending",comment:"")+" · "+shortLabel(assignment(index))}
        if batchMode,assignment(index) != nil{return NSLocalizedString("AIBatch_ReviewProtected",value:"Already assigned",comment:"")+" · "+shortLabel(assignment(index))}
        if competingPeople(index).count > 1 {
            return NSLocalizedString("Dialogue_CompetingCandidates", value: "Candidates disagree", comment: "") + " · " + NSLocalizedString("Dialogue_AICandidate", value: "AI candidate", comment: "") + " · " + competingPeople(index).map(\.name).joined(separator: " / ")
        }
        let withheld = withheldAIRanges[range].map { reason in
            switch reason {
            case "batch-hold":return NSLocalizedString("AIBatch_Withheld",value:"On hold — not applied",comment:"")
            case "quote-id": return NSLocalizedString("Dialogue_AIConflict", value: "AI returned conflicting speakers", comment: "")
            case "person-id": return NSLocalizedString("Dialogue_AIInvalidPerson", value: "AI returned an unknown character", comment: "")
            default: return NSLocalizedString("Dialogue_AIMissingQuote", value: "AI omitted this dialogue", comment: "")
            }
        }
        guard let candidate = aiRanges[range], let person = peopleByID[candidate.person] else { return withheld }
        let badge = NSLocalizedString("Dialogue_AICandidate",value:"AI candidate",comment:"")
        if let other = aiReview?.alternatives?[candidate.id], let alternative = peopleByID[other] {
            let change = NSLocalizedString("Dialogue_AIChange",value:"Changed proposal",comment:"")
            return ([badge, change, person.name + " → " + alternative.name] + [withheld].compactMap { $0 }).joined(separator: " · ")
        }
        return ([badge, person.name] + [withheld].compactMap { $0 }).joined(separator: " · ")
    }
    @objc private func confirmAICandidates() {
        guard !batchMode else{return}
        let ids = confirmableAIIDs
        guard let review = aiReview, !ids.isEmpty else { return }
        var failure: Error?
        let success = write { realm in
            do {
                let fresh = try AIAnalysisRealmStore.snapshot(realm:realm,novelID:novelID,chapter:chapterNumber)
                guard fresh.hash == review.snapshot.hash, fresh.quotes == review.snapshot.quotes else { throw AIAnalysisError.stale }
                _ = try AIAnalysisRealmStore.applyQuotes(realm:realm,snapshot:fresh,proposals:review.draft.effective(review.result.quotes),selected:ids)
            } catch { failure = error }
        }
        if let failure { maintenanceError(failure); return }
        if success {
            let indices = Set(review.snapshot.quotes.enumerated().filter { ids.contains($0.element.id) }.map(\.offset))
            removeAICandidates(ids)
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: String(format: NSLocalizedString("Dialogue_AccessibilityConfirmedCount", value: "Confirmed %d AI candidates", comment: ""), ids.count))
            }
            restoreAccessibilityFocus(to: indices)
        }
    }
    private func removeAICandidates(_ ids:Set<String>) {
        guard !ids.isEmpty, var review = aiReview else { return }
        review.result.quotes = review.result.quotes.map { ids.contains($0.id) ? .init(id:$0.id,personID:nil) : $0 }
        for id in ids {
            review.result.withheldQuotes?.removeValue(forKey: id)
            review.result.competingSpeakers?.removeValue(forKey: id)
            review.draft.corrections.removeValue(forKey:id)
            review.draft.selected.remove(id)
            review.alternatives?.removeValue(forKey:id)
        }
        do { try aiReviews.save(review) } catch { maintenanceError(error) }
        reloadAICandidates(); patch(Set(candidates.indices)); updateControls()
    }
    private func competingPeople(_ index: Int) -> [Person] {
        guard candidates.indices.contains(index), let review = aiReview,
              assignment(index) == nil, review.snapshot.quotes.indices.contains(index) else { return [] }
        let quote = review.snapshot.quotes[index]
        guard !review.snapshot.protects(quote.range) else { return [] }
        let range = candidates[index].range
        let ids = Set((review.result.competingSpeakers?[quote.id] ?? []) + [aiRanges[range]?.person, review.alternatives?[quote.id]].compactMap { $0 })
        return ids.compactMap { peopleByID[$0] }.sorted { $0.name < $1.name }
    }
    private var confirmableAIIDs: Set<String> {
        Set(aiRanges.compactMap { range, candidate in
            guard let index = document?.indexByRange[range], competingPeople(index).count < 2 else { return nil }
            return candidate.id
        })
    }
    private func chooseAIAlternative(_ index:Int) {
        guard let review = aiReview, review.snapshot.quotes.indices.contains(index) else { return }
        let quote = review.snapshot.quotes[index]
        let choices = competingPeople(index)
        guard choices.count > 1 else { toggle(index); return }
        let alert = sheet(NSLocalizedString("Dialogue_CompetingCandidates", value: "Candidates disagree · choose", comment: ""))
        for person in choices {
            let title = String(format: NSLocalizedString("Dialogue_AdoptCandidate", value: "Adopt %@", comment: ""), person.name)
            alert.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                guard let self, var latest = self.aiReview, latest.snapshot.hash == review.snapshot.hash,
                      self.candidates.indices.contains(index), self.assignment(index) == nil,
                      self.competingPeople(index).contains(where: { $0.id == person.id }),
                      latest.snapshot.quotes[index].id == quote.id else { return }
                latest.result.quotes = latest.result.quotes.map { $0.id == quote.id ? .init(id: $0.id, personID: person.id) : $0 }
                latest.draft.corrections.removeValue(forKey: quote.id)
                latest.alternatives?.removeValue(forKey: quote.id)
                latest.result.competingSpeakers?.removeValue(forKey: quote.id)
                latest.result.withheldQuotes?.removeValue(forKey: quote.id)
                do { try self.aiReviews.save(latest) } catch { self.maintenanceError(error); return }
                self.reloadAICandidates(); self.patch([index]); self.updateControls()
                self.restoreAccessibilityFocus(to: [index])
            })
        }
        let selectionTitle = selected.contains(index)
            ? NSLocalizedString("Dialogue_DeselectLine", value: "Deselect dialogue", comment: "")
            : NSLocalizedString("Dialogue_SelectLine", value: "Select dialogue", comment: "")
        alert.addAction(UIAlertAction(title: selectionTitle, style: .default) { [weak self] _ in
            self?.toggle(index)
            self?.restoreAccessibilityFocus(to: [index])
        })
        alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""),style:.cancel) { [weak self] _ in
            self?.restoreAccessibilityFocus(to: [index])
        })
        showEditor(alert)
    }
    @objc private func openAIAttribution(){openAIAnalysis(mode:.dialogue)}
    fileprivate func openAIAnalysis(mode:AIAnalysisMode) {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle {
            NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("AuthoredPreview_ManualOnly",
                value: "This developer preview supports manual editing only. No AI request was sent.", comment: ""))
            return
        }
        #endif
        guard #available(iOS 16,*),!loading,onCloseBatchReview==nil else{return}
        _ = refreshOrdinaryBatch()
        preview.stop();savePosition()
        var testingStore: AIConnectionStore?
        var testingCompatible: AICompatibleConnection?
        #if DEBUG && targetEnvironment(simulator)
        if batchFixtureStore==nil,ProcessInfo.processInfo.arguments.contains("-ManualDialogueAICompletion") {
            let store = AIConnectionStore(file: nil, secrets: AIMemorySecrets())
            if let id = try? store.addCompatible(baseURL: "http://127.0.0.1:1234", key: ""),
               var connection = try? store.record(id) {
                connection.models = [.init(id: "fixture-model", name: "Synthetic model", efforts: [])]
                connection.modelID = "fixture-model"
                connection.status = .connected
                connection.contextLimit = 65_536
                try? store.update(connection)
            }
            testingStore = store
            testingCompatible = AICompatibleConnection(store: store, http: AIAnalysisUIFixture.HTTP())
        }
        #endif
        openBatchAnalysis(testingStore:testingStore,testingCompatible:testingCompatible,entryMode:mode)
    }

    @available(iOS 16, *)
    private func openLegacyAIReview(chapter:Int,mode:AIAnalysisMode,testingStore:AIConnectionStore?,testingCompatible:AICompatibleConnection?) {
        do {if try aiReviews.load(novelID,chapter,mode:mode)==nil{return}}catch {}
        guard let overview=navigationController?.topViewController else{return}
        let inlineDialogue=mode == .dialogue && ordinaryBatchDraft==nil
        let screen=AIAnalysisView(novelID:novelID,chapter:chapter,mode:mode,onFinished:{[weak self,weak overview] in
            if inlineDialogue,let self,let navigation=self.navigationController {
                self.chapterNumber=chapter;navigation.popToViewController(self,animated:true)
            }else if let overview {overview.navigationController?.popToViewController(overview,animated:true)}
        },addPerson:{[weak self] raw in
            guard let self else{throw AIAnalysisError.stale}
            let name=try CharacterAliases.name(raw),person=RealmManualDialoguePerson();person.novelID=self.novelID;person.name=name
            guard self.write({realm in realm.add(person)}) else{throw AIConnectionError.storage_failed}
            return AIAnalysisPerson(id:person.id,name:name,speakerID:person.speakerID)
        },store:testingStore,compatible:testingCompatible,onChoosePage:{[weak overview] in
            guard let overview else{return};overview.navigationController?.popToViewController(overview,animated:true)
        },integratedDialogue:inlineDialogue,legacyReviewOnly:true,load:{[weak self] chapter in
            guard let self else{throw AIAnalysisError.stale}
            var result:Result<AIAnalysisSnapshot,Error>!
            RealmUtil.RealmBlock{realm in result=Result{try AIAnalysisRealmStore.snapshot(realm:realm,novelID:self.novelID,chapter:chapter,includeVoiceOnly:mode == .people)}}
            return try result.get()
        },apply:{[weak self] snapshot,result,selected,merge in
            guard let self,snapshot.novelID==self.novelID else{throw AIAnalysisError.stale}
            var error:Error?,count=AIAnalysisApplySummary()
            let saved=self.write {realm in
                do {
                    count = try mode == .people
                        ? AIAnalysisRealmStore.applyPeople(realm:realm,snapshot:snapshot,proposals:result.people,selected:selected,mergeTargets:merge,plan:result.peoplePlan)
                        : AIAnalysisApplySummary(assignments:AIAnalysisRealmStore.applyQuotes(realm:realm,snapshot:snapshot,proposals:result.quotes,selected:selected,assignmentIDs:result.assignmentIDs))
                } catch let caught {error=caught}
            }
            if let error{throw error};guard saved else{throw AIConnectionError.storage_failed};return count
        })
        navigationController?.pushViewController(UIHostingController(rootView:screen),animated:true)
    }
    @available(iOS 16, *)
    private func detachOrdinaryBatch() {
        if ownsOrdinaryBatch {ordinaryBatchStore.release(novelID,owner:ordinaryBatchOwner);ownsOrdinaryBatch=false}
        if onCloseBatchReview==nil {batchReviewContext=nil;ordinaryBatchDraft=nil;batchDraft=nil;navigationItem.prompt=nil}
    }
    @available(iOS 16, *)
    private func ordinaryBatchLoad(_ chapter:Int)throws->AIAnalysisSnapshot {
        try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.snapshot(realm:realm,novelID:novelID,chapter:chapter,includeVoiceOnly:true)}}.get()
    }
    @available(iOS 16, *)
    private func ordinaryBatchRule()throws->String {
        try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.batchRule(realm:realm,novelID:novelID,allowUnconfigured:true)}}.get()
    }
    @available(iOS 16, *)
    private func batchCommitted(_ draft:AIBatchDraft)->Bool {
        RealmUtil.RealmBlock{AIAnalysisRealmStore.hasAdoptedCompletedPages(realm:$0,draft:draft)}
    }
    @available(iOS 16, *)
    @discardableResult private func refreshOrdinaryBatch()->Bool {
        let previous=documentDisplaysBatch
        guard onCloseBatchReview==nil,let draft=try? ordinaryBatchStore.load(novelID),draft.autoRunID==nil,draft.localPendingRunID==nil else{detachOrdinaryBatch();return previous}
        if !ownsOrdinaryBatch{ownsOrdinaryBatch=ordinaryBatchStore.acquire(novelID,owner:ordinaryBatchOwner)}
        guard ownsOrdinaryBatch else{return false}
        let active:AIBatchDraft
        do{
            guard let recovered=try AIBatchReviewAdoption.recover(draft,store:ordinaryBatchStore,rule:ordinaryBatchRule,load:ordinaryBatchLoad,committed:batchCommitted) else{detachOrdinaryBatch();return previous}
            active=recovered
        }catch{detachOrdinaryBatch();return previous}
        ordinaryBatchDraft=active
        lastChapter=max(lastChapter,active.last,RealmUtil.RealmBlock{RealmNovel.SearchNovelWith(realm:$0,novelID:novelID)?.lastChapterNumber ?? 1})
        if active.pages.contains(where:{$0.chapter==chapterNumber && active.isReviewable($0)}) {
            let context=AIBatchPageReviewContext(novelID:novelID,chapter:chapterNumber,lastChapter:lastChapter,store:ordinaryBatchStore,owner:ordinaryBatchOwner,load:{[weak self] chapter in guard let self else{throw AIAnalysisError.stale};return try self.ordinaryBatchLoad(chapter)},rule:{[weak self] in guard let self else{throw AIAnalysisError.stale};return try self.ordinaryBatchRule()})
            batchReviewContext=(try? context.current()) != nil ? context:nil
        }else{batchReviewContext=nil;batchDraft=nil;navigationItem.prompt=nil}
        updateControls()
        return previous != (batchReviewContext != nil)
    }
    @objc private func adoptOrdinaryBatch() {
        guard #available(iOS 16,*),ownsOrdinaryBatch,(ordinaryBatchDraft?.completedPages ?? 0)>0 else{return}
        let title=NSLocalizedString("AIBatch_OrdinaryAdopt",value:"Adopt completed pages",comment:"")
        let alert=UIAlertController(title:title,message:NSLocalizedString("AIBatch_ApplyNotice",value:"Only selected new characters and compatible dialogue candidates will be saved. Existing assignments will not be overwritten.",comment:""),preferredStyle:.alert)
        alert.addAction(.init(title:NSLocalizedString("AIBatch_Cancel",value:"Cancel",comment:""),style:.cancel))
        alert.addAction(.init(title:title,style:.default){[weak self] _ in
            guard let self,self.ownsOrdinaryBatch else{return}
            do {
                guard let draft=try self.ordinaryBatchStore.load(self.novelID) else{throw AIAnalysisError.stale}
                _ = try AIBatchReviewAdoption.adopt(draft,store:self.ordinaryBatchStore,rule:self.ordinaryBatchRule,load:self.ordinaryBatchLoad,apply:{intent in
                    var failure:Error?,summary=AIAnalysisApplySummary()
                    guard self.write(reportError:{failure=$0},allowBatchAdoption:true,{realm in summary=try AIAnalysisRealmStore.adoptCompletedPages(realm:realm,draft:intent)}) else{throw failure ?? AIConnectionError.storage_failed}
                    return summary
                },committed:self.batchCommitted)
                self.preparePage()
            }catch{self.maintenanceError(error)}
        })
        showEditor(alert)
    }
    @objc private func resumeOrdinaryBatch() {
        guard #available(iOS 16,*) else{return}
        openBatchAnalysis(directlyResume:true)
    }

    @objc private func summaryOrdinaryBatch() {
        guard #available(iOS 16,*) else{return};openBatchAnalysis()
    }

    // Enable only for the isolated simulator fixture until the local mode
    // transitions and legacy migration path have been verified end-to-end.
    private var canStartLocalPendingWorkflow:Bool {
        #if DEBUG && targetEnvironment(simulator)
        return !RealmUtil.IsUseCloudRealm() && ProcessInfo.processInfo.arguments.contains("-ManualDialogueLocalPendingFixture")
        #else
        return false
        #endif
    }

    @available(iOS 16, *)
    private func openBatchAnalysis(testingStore:AIConnectionStore?=nil,testingCompatible:AICompatibleConnection?=nil,directlyResume:Bool=false,entryMode:AIAnalysisMode?=nil,additionalMode:AIAnalysisMode?=nil) {
        // Overview is part of this editor's flow. Share its lease and keep the
        // rendered draft intact while the overview is on top.
        if !ownsOrdinaryBatch {ownsOrdinaryBatch=ordinaryBatchStore.acquire(novelID,owner:ordinaryBatchOwner)}
        var batchStore=testingStore,batchCompatible=testingCompatible
        #if DEBUG && targetEnvironment(simulator)
        if let testingStore{batchFixtureStore=testingStore;batchFixtureCompatible=testingCompatible}
        if batchStore==nil {batchStore=batchFixtureStore;batchCompatible=batchFixtureCompatible}
        #endif
        let environment=AIConnectionEnvironment.shared
        let ruleReady=self.ruleReady
        let localPending=canStartLocalPendingWorkflow
            let screen=AIBatchAnalysisView(novelID:self.novelID,initialChapter:self.chapterNumber,lastChapter:self.lastChapter,store:batchStore ?? environment.store,chatGPT:environment.connection,compatible:batchCompatible ?? environment.compatible,load:{[weak self] chapter in
                guard let self else{throw AIAnalysisError.stale}
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.snapshot(realm:realm,novelID:self.novelID,chapter:chapter,includeVoiceOnly:true)}}.get()
            },rule:{[weak self] in
                guard let self else{throw AIAnalysisError.stale}
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.batchRule(realm:realm,novelID:self.novelID,allowUnconfigured:true)}}.get()
            },apply:{[weak self] draft in
                guard let self,draft.novelID==self.novelID else{throw AIAnalysisError.stale}
                var failure:Error?,summary=AIAnalysisApplySummary()
                guard self.write(reportError:{failure=$0},{realm in summary=try AIAnalysisRealmStore.adoptCompletedPages(realm:realm,draft:draft)}) else{throw failure ?? AIConnectionError.storage_failed};return summary
            },reviewCommitted:{draft in
                RealmUtil.RealmBlock{AIAnalysisRealmStore.hasAdoptedCompletedPages(realm:$0,draft:draft)}
            },onReviewAvailable:{[weak self] chapter,status in
                guard let self else{return};self.chapterNumber=chapter;self.ordinaryBatchStatus=status
                let active=try? self.ordinaryBatchStore.load(self.novelID)
                let mode=entryMode ?? additionalMode ?? (active?.phases == .peopleOnly || active?.speakerWasFirst == true ? .people:.dialogue)
                if mode == .people,active?.onePageEntry==true,let people=self.navigationController?.viewControllers.last(where:{$0 is ManualDialoguePeopleViewController}) {
                    if self.refreshOrdinaryBatch(){self.preparePage()}else{self.refreshMetadata(force:true)}
                    self.navigationController?.popToViewController(people,animated:true)
                    self.showSingleExtractionNotice(active)
                } else {
                    self.navigationController?.popToViewController(self,animated:true)
                }
            },localLoad:localPending ? {[weak self] chapter,run in
                guard let self else{throw AIAnalysisError.stale}
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.snapshot(realm:realm,novelID:self.novelID,chapter:chapter,includeVoiceOnly:true,excludingPendingRunID:run)}}.get()
            }:nil,localReceipt:localPending ? {source,mode in
                try RealmUtil.RealmBlock{realm in Result {
                    let rule=try AIAnalysisRealmStore.batchRule(realm:realm,novelID:source.novelID,allowUnconfigured:mode == .people)
                    return AIAnalysisRealmStore.hasPendingPhase(realm:realm,snapshot:source,rule:rule,mode:mode)
                }}.get()
            }:nil,publishLocal:localPending ? {[weak self] draft in
                guard let self else{throw AIAnalysisError.stale}
                var failure:Error?
                guard self.write(reportError:{failure=$0},{try AIAnalysisRealmStore.materializeLocalPending(realm:$0,draft:draft)}) else{throw failure ?? AIConnectionError.storage_failed}
            }:nil,localReviewChapters:localPending ? {[weak self] in
                guard let self else{return []}
                return RealmUtil.RealmBlock{realm in
                    AIAnalysisRealmStore.pendingReviewChapters(realm: realm, novel: self.novelID)
                }
            }:nil,settleLocal:localPending ? {[weak self] chapter,accept in
                guard let self else{throw AIAnalysisError.stale}
                var failure:Error?
                guard self.write(reportError:{failure=$0},{try AIAnalysisRealmStore.settleLocalPending(realm:$0,novelID:self.novelID,chapters:[chapter],accept:accept)}) else{throw failure ?? AIConnectionError.storage_failed}
                self.refreshMetadata(force:true)
            }:nil,loadLocalEvidence:localPending ? {[weak self] in
                guard let self else{return []}
                return RealmUtil.RealmBlock{AIAnalysisRealmStore.localEvidence(realm:$0,novelID:self.novelID)}
            }:nil,adoptLocalVoice:localPending ? {[weak self] receipt,person in
                guard let self else{throw AIAnalysisError.stale}
                var failure:Error?,changed=false
                guard self.write(reportError:{failure=$0},{changed=try AIAnalysisRealmStore.adoptLocalVoice(realm:$0,novelID:self.novelID,receiptID:receipt,personID:person)}) else{throw failure ?? AIConnectionError.storage_failed}
                self.refreshMetadata(force:true)
                return changed
            }:nil,hasConfiguredRule:ruleReady,onConfigureRule:{[weak self] in
                guard let self else{return};self.navigationController?.popToViewController(self,animated:false);self.openRuleSettings()
            },onLegacyReview:{[weak self] chapter,mode in
                self?.openLegacyAIReview(chapter:chapter,mode:mode,testingStore:batchStore,testingCompatible:batchCompatible)
            },initialStatus:ordinaryBatchStatus,directlyResume:directlyResume,sharedOwner:ordinaryBatchOwner,entryMode:entryMode,additionalMode:additionalMode,autoBegin:{draft in
                guard !RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale}
                try RealmUtil.RealmBlock{realm in Result{try realm.write{try AIAnalysisRealmStore.beginAutoRun(realm:realm,draft:draft)}}}.get()
            },autoApply:{[weak self] draft in
                guard let self,!RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale}
                let status=try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.autoStatus(realm:realm,draft:draft)}}.get();guard !status.1 else{throw AIAnalysisError.stale}
                for page in draft.pages.filter({$0.dialogue != nil}).dropFirst(status.0) {
                    // Existing single-page review choices belong to the user, not this run.
                    let saved=try self.aiReviews.load(draft.novelID,page.chapter)
                    let excluded=Set(saved?.snapshot.hash==page.source.hash ? saved?.snapshot.quotes.map(\.id) ?? []:[])
                    var failure:Error?
                    guard self.write(reportError:{failure=$0},{realm in _=try AIAnalysisRealmStore.applyAutoPage(realm:realm,draft:draft,page:page,excluded:excluded)}) else{throw failure ?? AIConnectionError.storage_failed}
                }
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.autoStatus(realm:realm,draft:draft)}}.get().0
            },autoStatus:{draft in
                guard !RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale}
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.autoStatus(realm:realm,draft:draft)}}.get()
            },autoUndo:{[weak self] runID in
                guard let self,!RealmUtil.IsUseCloudRealm() else{throw AIAnalysisError.stale};var failure:Error?,count=0
                guard self.write(reportError:{failure=$0},{realm in count=try AIAnalysisRealmStore.undoAutoRecord(realm:realm,novelID:self.novelID,runID:runID)}) else{throw failure ?? AIConnectionError.storage_failed};return count
            },autoHistory:{[weak self] in
                guard let self,!RealmUtil.IsUseCloudRealm() else{return []}
                return try RealmUtil.RealmBlock{realm in Result{try AIAnalysisRealmStore.autoHistory(realm:realm,novelID:self.novelID)}}.get()
            },windowScene:self.navigationController?.view.window?.windowScene)
            self.navigationController?.pushViewController(UIHostingController(rootView:screen),animated:true)
    }

    private func showSingleExtractionNotice(_ draft:AIBatchDraft?) {
        guard let draft,draft.complete,draft.phases.extractsPeople,draft.newPeople.isEmpty else{return}
        let title=NSLocalizedString("AIBatch_NoNewPeople",value:"No new characters found",comment:"")
        let names=Array(Set(draft.existingDetections.map(\.name))).sorted()
        let hasVoice=draft.existingDetections.contains{$0.recommendation != nil}
        var lines:[String]=[]
        if !names.isEmpty{lines.append(NSLocalizedString("AIBatch_AlreadyRegistered",value:"Already registered: ",comment:"")+names.joined(separator:", "))}
        if hasVoice{lines.append(NSLocalizedString("AIBatch_ExistingVoiceAvailable",value:"Voice suggestions are available for registered characters.",comment:""))}
        let alert=UIAlertController(title:title,message:lines.isEmpty ? nil:lines.joined(separator:"\n"),preferredStyle:.alert)
        alert.addAction(.init(title:"OK",style:.default))
        if let coordinator=navigationController?.transitionCoordinator {
            coordinator.animate(alongsideTransition:nil){[weak self] _ in self?.showEditor(alert)}
        }else{showEditor(alert)}
    }

    @objc private func openPeople() {
        savePosition()
        let screen = ManualDialoguePeopleViewController(style: .insetGrouped)
        screen.editor = self
        metadataChanged = { [weak screen] in screen?.refreshPeopleRows() }
        navigationController?.pushViewController(screen, animated: true)
    }
    fileprivate func peopleAvatar(_ index: Int) -> UIImage? {
        guard people.indices.contains(index) else { return nil }
        return ManualDialogueAvatar.image(personID: people[index].id, style: people[index].avatar)
    }
    fileprivate func hasCustomAvatar(_ index: Int) -> Bool {
        people.indices.contains(index) && people[index].avatar != nil
    }
    fileprivate func editAvatar(_ index: Int) {
        guard people.indices.contains(index) else { return }
        let person = people[index]
        let draftPerson=batchPersonAccepted(index) != nil
        guard !draftPerson || batchDraft?.mergedPeople?[person.id]==nil else{return}
        let initialCategory = RealmUtil.RealmBlock { realm -> ManualDialogueAvatar.Category? in
            if self.batchMode {return ManualDialogueAvatar.initialArtworkCategory(speaker:RealmSpeakerSetting.SearchFromWith(realm:realm,name:person.speakerID),realm:realm)}
            guard let current = realm.object(ofType: RealmManualDialoguePerson.self,forPrimaryKey:person.id),
                  !current.isDeleted,current.novelID==self.novelID,!current.speakerID.isEmpty else { return nil }
            return ManualDialogueAvatar.initialArtworkCategory(speaker:RealmSpeakerSetting.SearchFromWith(realm:realm,name:current.speakerID),realm:realm)
        }
        let screen = ManualDialogueAvatarEditor(personID: person.id, initialCategory: initialCategory, save: { [weak self] style in
            guard let self else { return false }
            let json: String
            if let style {
                guard let data = try? JSONEncoder().encode(style) else { return false }
                json = String(decoding: data, as: UTF8.self)
            } else { json = "" }
            if draftPerson,let context=self.batchReviewContext{do{try context.setAvatar(person.id,style:json);self.refreshMetadata(force:true);return true}catch{return false}}
            var found = false
            let saved = self.write { realm in
                guard let current = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: person.id),
                      !current.isDeleted, current.novelID == self.novelID else { return }
                current.avatarStyleJSON = json
                if current.aiReviewState == AIAnalysisRealmStore.pendingState {current.aiReviewState=""}
                current.updatedDate = Date()
                found = true
            }
            if saved && found { self.refreshMetadata() }
            return saved && found
        }, close: { [weak self] in
            guard let self, let navigation = self.navigationController else { return }
            if let screen = navigation.viewControllers.last(where: { $0 is ManualDialoguePeopleViewController }) as? ManualDialoguePeopleViewController,
               let currentIndex = self.people.firstIndex(where: { $0.id == person.id }) {
                screen.avatarFocusIndex = currentIndex
            }
            navigation.popViewController(animated: true)
        },
            style: person.avatar ?? ManualDialogueAvatar.initial(personID: person.id),allowImageManagement:!draftPerson)
        navigationController?.pushViewController(UIHostingController(rootView: screen), animated: true)
    }
    fileprivate func peopleRows() -> [(String, String)] { people.map { person in
        let voice=voiceLabel(person.speakerID)
        return (person.name,person.pending ? NSLocalizedString("AIBatch_LocalPendingBadge",value:"AI pending",comment:"")+" · "+voice:voice)
    } }
    fileprivate func peopleIDs() -> [String] { people.map(\.id) }
    fileprivate var isBatchReview:Bool{batchMode}
    fileprivate var isBatchReviewReady:Bool{batchMode && ruleReady}
    fileprivate func batchPersonAccepted(_ index:Int)->Bool?{
        guard let draft=batchDraft,people.indices.contains(index),draft.newPeople.contains(where:{$0.id==people[index].id}) else{return nil}
        return draft.isAccepted(people[index].id)
    }
    fileprivate func batchVoiceDescription(_ index:Int)->String? {
        guard let draft=batchDraft,people.indices.contains(index),let p=draft.newPeople.first(where:{$0.id==people[index].id}),draft.personVoices?[p.id]==nil,let voice=p.recommendedVoice else{return nil}
        let proposal=AIPersonProposal(id:p.id,name:p.name,evidence:p.evidence,selectedVoice:voice,voiceReason:p.voiceReason)
        return String(format:NSLocalizedString("AIBatch_VoiceRecommendation",value:"Recommended voice: %@ — %@",comment:""),voiceLabel(voice.speakerID),proposal.displayVoiceReason)
    }
    fileprivate func batchPersonIsMerged(_ index:Int)->Bool{people.indices.contains(index) && batchDraft?.mergedPeople?[people[index].id] != nil}
    fileprivate func batchCanEditPerson(_ index:Int)->Bool {guard ruleReady,batchPersonAccepted(index) != nil,people.indices.contains(index) else{return false};return batchDraft?.mergedPeople?[people[index].id]==nil}
    fileprivate func batchMergePerson(_ index:Int){
        guard batchCanEditPerson(index),let context=batchReviewContext,let draft=batchDraft else{return}
        let source=people[index]
        let rows=people.filter{$0.id != source.id && draft.isAccepted($0.id)}.map{($0.id,$0.name)}
        let picker=ManualPersonMergeTargetPicker(rows:rows){[weak self] target in
            guard let self else{return};let name=self.peopleByID[target]?.name ?? ""
            let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Merge_characters",value:"Merge characters?",comment:""),message:String(format:NSLocalizedString("AIBatch_MergeNotice",value:"Merge %@ into %@ in this draft? All pending assignments will follow the target. Its voice and icon will be kept.",comment:""),source.name,name),preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""),style:.cancel))
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Merge_characters",value:"Merge characters",comment:""),style:.default){[weak self] _ in guard let self else{return};do{try context.merge(source.id,into:target);self.refreshMetadata(force:true);if let screen=self.navigationController?.viewControllers.last(where:{$0 is ManualDialoguePeopleViewController}){self.navigationController?.popToViewController(screen,animated:true)}else{self.navigationController?.popViewController(animated:true)}}catch{self.maintenanceError(error)}})
            self.navigationController?.topViewController?.present(alert,animated:true)
        };navigationController?.pushViewController(picker,animated:true)
    }
    fileprivate func batchPersonEvidence(_ index:Int)->String? {
        guard let draft=batchDraft,people.indices.contains(index) else{return nil}
        let id=people[index].id
        return draft.pages.flatMap{page in (page.newPeople ?? []).filter{draft.resolvedPerson($0.id)==id}.map{person in
            String(format:NSLocalizedString("AIBatch_OriginEntry",value:"Page %d: %@",comment:""),page.chapter,person.name)+"\n"+person.evidence
        }}.joined(separator:"\n\n")
    }
    fileprivate func existingVoiceDraftRows()->[(id:String,name:String,voice:String,accepted:Bool)] {
        guard let draft=batchDraft,draft.onePageEntry==true else{return []}
        return RealmUtil.RealmBlock{realm in
            draft.existingDetections.compactMap{item in
                guard let recommendation=item.recommendation,let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:item.personID),
                      !person.isDeleted,person.novelID==novelID,!AIAnalysisRealmStore.hasValidSpeechSetting(person.speakerID,realm:realm) else{return nil}
                return (id:item.personID,name:person.name,voice:voiceLabel(recommendation.speakerID),accepted:draft.acceptedExistingVoices?.contains(item.personID)==true)
            }
        }
    }
    fileprivate func toggleExistingVoiceDraft(_ id:String,accepted:Bool) {
        guard let context=batchReviewContext else{return}
        do{try context.setExistingVoiceChoice(id,accepted:accepted);refreshMetadata(force:true)}catch{maintenanceError(error)}
    }
    fileprivate func rejectedDraftPeople()->[(id:String,name:String)] {
        guard let draft=batchDraft else{return []}
        return draft.visibleNewPeople.filter{draft.rejectedPeople.contains($0.id)}.map{($0.id,draft.provisionalName($0))}
    }
    fileprivate func restoreDraftPerson(_ id:String){
        guard let context=batchReviewContext else{return}
        do{try context.setAccepted(personID:id,accepted:true);refreshMetadata(force:true)}catch{maintenanceError(error)}
    }
    fileprivate func rejectDraftPerson(_ index:Int){
        guard batchCanEditPerson(index),let context=batchReviewContext,let draft=batchDraft else{return}
        let person=people[index],count=draft.draftReferenceCount(person.id)
        let title=NSLocalizedString("AIBatch_ReviewRejected",value:"Not accepted",comment:"")
        let message=String(format:NSLocalizedString("AIBatch_RejectImpact",value:"Reject %@? %d dialogue lines in this draft will be left unassigned. You can restore this character from Rejected candidates.",comment:""),person.name,count)
        let alert=UIAlertController(title:title,message:message,preferredStyle:.alert)
        alert.addAction(.init(title:NSLocalizedString("AIBatch_Cancel",value:"Cancel",comment:""),style:.cancel))
        alert.addAction(.init(title:title,style:.destructive){[weak self] _ in
            guard let self else{return}
            do{try context.rejectPerson(person.id,expectedCount:count);self.refreshMetadata(force:true)}catch{self.maintenanceError(error)}
        })
        showEditor(alert)
    }
    private func renameProvisionalPerson(_ index:Int) {
        guard batchCanEditPerson(index),let context=batchReviewContext,let draft=batchDraft else{return}
        let person=people[index]
        guard let candidate=draft.newPeople.first(where:{$0.id==person.id}) else{return}
        let editor=ManualCharacterEditor(name:person.name,aliases:draft.provisionalAliases(candidate),save:{[weak self] name,aliases in
            guard let self else{throw AIAnalysisError.stale}
            try context.editPerson(person.id,name:name,aliases:aliases)
            self.refreshMetadata(force:true);self.navigationController?.popViewController(animated:true)
        },merge:{[weak self] in
            guard let self,let current=self.people.firstIndex(where:{$0.id==person.id}) else{return}
            self.batchMergePerson(current)
        })
        navigationController?.pushViewController(UIHostingController(rootView:editor),animated:true)
    }
    fileprivate func novelDefaultSpeakerLabel() -> String {
        RealmUtil.RealmBlock { realm in RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.defaultSpeakerWith(realm: realm)?.displayTitle ?? "" }
    }
    fileprivate func auditionPerson(_ index: Int) {
        guard people.indices.contains(index) else { return }
        let id = "person:" + people[index].id
        if preview.activeID == id { preview.stop(); return }
        guard preview.activeID == nil, let voice = voices.first(where: { $0.0 == people[index].speakerID })?.1 else { return }
        audition(voice, id: id)
    }
    fileprivate func auditionNarration() {
        if preview.activeID == "narration" { preview.stop(); return }
        guard preview.activeID == nil else { return }
        RealmUtil.RealmBlock { realm in
            if let speaker = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.defaultSpeakerWith(realm: realm) { audition(SpeakerSetting(from: speaker), id: "narration") }
        }
    }
    fileprivate func stopPeopleAudition() { preview.stop() }

    fileprivate func staleRows() -> [String] { stale.map { label($0) } }
    fileprivate func peopleAction(_ index: Int) { if people.indices.contains(index) { chooseVoice(person: people[index]) } }
    fileprivate func renamePerson(_ index: Int) { if people.indices.contains(index) { if batchPersonAccepted(index) != nil {renameProvisionalPerson(index)}else{nameDialog(person: people[index])} } }
    fileprivate func removeStale(_ index: Int) {
        guard stale.indices.contains(index) else { return }; let id = stale[index].id
        let alert = UIAlertController(title: NSLocalizedString("IrodoriL10n_Clear_expired_records", value: "Clear expired records", comment: "Irodori and AI interface"), message: NSLocalizedString("IrodoriL10n_Delete_assignments_for_the_previous_text", value: "Delete assignments for the previous text.", comment: "Irodori and AI interface"), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Remove", value: "Remove", comment: "Irodori and AI interface"), style: .destructive) { [weak self] _ in
            self?.write { realm in
                guard let self,let row=FixedChapterDialogueAssignments.find(realm,novelID:self.novelID,chapter:self.chapterNumber,id:id) else{return}
                if row.realm==nil { try FixedChapterDialogueAssignments.replace(realm,row:row,with:nil) }
                else {RealmUtil.Delete(realm:realm,model:row)}
            }
        }); alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"), style: .cancel)); showEditor(alert)
    }
    @discardableResult
    private func write(reportError: ((Error) -> Void)? = nil, allowBatchAdoption:Bool=false, _ body: (Realm) throws -> Void) -> Bool {
        guard !isIsolatedPreview else{return false}
        guard onCloseBatchReview==nil || !batchMode || allowBatchAdoption else{reportError?(AIAnalysisError.stale);return false}
        preview.stop()
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        let localPreview = DeveloperAuthoredProfile.selectedBundle
        #else
        let localPreview = false
        #endif
        if !localPreview {
            let reader = StorySpeaker.shared
            if RealmStoryBulk.StoryIDToNovelID(storyID: reader.storyID) == novelID {
                RealmUtil.RealmBlock { realm in reader.StopSpeech(realm: realm, stopAudioSession: true) }
                reader.isNeedApplySpeechConfigs = true
            }
        }
        var succeeded = false
        var failure: Error?
        RealmUtil.RealmBlock { realm in
            do {
                #if DEBUG && targetEnvironment(simulator)
                if ManualDialogueUITestFixture.enabled && ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingSaveFailure") {
                    throw NSError(domain: "ManualDialogueUITest", code: 1)
                }
                #endif
                try realm.write { try body(realm) }; succeeded = true
            } catch { failure = error; succeeded = false }
        }
        guard succeeded else {
            if let reportError, let failure { reportError(failure); return false }
            let alert = UIAlertController(title: NSLocalizedString("IrodoriL10n_Could_not_save", value: "Could not save", comment: "Irodori and AI interface"), message: NSLocalizedString("IrodoriL10n_Your_selection_has_been_kept_Try_again", value: "Your selection has been kept. Try again.", comment: "Irodori and AI interface"), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface"), style: .cancel)); showEditor(alert)
            return false
        }
        if !localPreview, VoicevoxCacheGenerator.shared.runningNovelID == novelID {
            VoicevoxCacheGenerator.shared.stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Character_or_dialogue_assignments_changed", value: "Character or dialogue assignments changed", comment: "Irodori and AI interface")))
        }
        refreshMetadata(); return true
    }
    @objc fileprivate func addPerson() { nameDialog(person: nil) }
    private func nameDialog(person: Person?) {
        #if DEBUG && targetEnvironment(simulator)
        if isIsolatedPreview {
            guard isIsolatedCastTrial,let person,let aliases=try? CharacterAliases.decode(person.aliasesJSON,canonical:person.name) else{return}
            let editor=ManualCharacterEditor(name:person.name,aliases:aliases,save:{_,_ in throw AIAnalysisError.stale},
                merge:{[weak self] in self?.mergePerson(person)},nameEditingEnabled:false)
            navigationController?.pushViewController(UIHostingController(rootView:editor),animated:true)
            return
        }
        #endif
        if let person {
            do {
                let aliases=try CharacterAliases.decode(person.aliasesJSON,canonical:person.name)
                let editor=ManualCharacterEditor(name:person.name,aliases:aliases,save:{[weak self] name,aliases in
                    guard let self else{throw CharacterAliasError.stale}
                    var error:Error?
                    let saved=self.write {realm in
                        do{try CharacterAliases.update(realm:realm,id:person.id,expectedName:person.name,expectedAliases:person.aliasesJSON,name:name,aliases:aliases)}catch let caught{error=caught}
                    }
                    if let error{throw error};guard saved else{throw AIConnectionError.storage_failed}
                    self.navigationController?.popViewController(animated:true)
                },merge:{[weak self] in self?.mergePerson(person)},remove:{[weak self] in self?.deletePerson(person)})
                navigationController?.pushViewController(UIHostingController(rootView:editor),animated:true)
            } catch {
                let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Cannot_edit_character", value: "Cannot edit character", comment: "Irodori and AI interface"),message:error.localizedDescription,preferredStyle:.alert)
                alert.addAction(UIAlertAction(title:"OK",style:.default));showEditor(alert)
            }
            return
        }
        let alert = UIAlertController(title: person == nil ? NSLocalizedString("IrodoriL10n_Add_character_8571bd", value: "Add character", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Edit_name", value: "Edit name", comment: "Irodori and AI interface"), message: nil, preferredStyle: .alert)
        alert.addTextField { $0.placeholder = NSLocalizedString("IrodoriL10n_Character_name", value: "Character name", comment: "Irodori and AI interface"); $0.text = person?.name; $0.clearButtonMode = .whileEditing; $0.accessibilityIdentifier = "ManualDialoguePersonName" }
        alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface"), style: .default) { [weak self, weak alert] _ in
            guard let self, let name = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
            self.write { realm in
                let p = person.flatMap { realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: $0.id) } ?? RealmManualDialoguePerson()
                p.novelID = self.novelID; p.name = name; p.updatedDate = Date(); realm.add(p, update: .modified)
            }
        }); alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"), style: .cancel)); showEditor(alert)
    }
    private func maintenanceError(_ error:Error) {
        let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Nothing_changed", value: "Nothing changed", comment: "Irodori and AI interface"),message:error.localizedDescription,preferredStyle:.alert);alert.addAction(UIAlertAction(title:"OK",style:.default));showEditor(alert)
    }
    private func deletePerson(_ person:Person) {
        do {
            let expected=try RealmUtil.RealmBlock{realm -> Result<ManualPersonMaintenance.Preview,Error> in Result{try ManualPersonMaintenance.preview(realm:realm,novelID:self.novelID,sourceID:person.id)}}.get()
            let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Delete_character_211ee7", value: "Delete character?", comment: "Irodori and AI interface"),message:String(format: NSLocalizedString("IrodoriL10n_Delete_and_return_dialogue_assignments_across_all_chapters_to_unassi", value: "Delete %@ and return dialogue assignments across all chapters (%@) to unassigned. The text will not be deleted. This cannot be undone.", comment: "Irodori and AI interface"), String(describing: expected.source.name), String(describing: expected.assignments.count)),preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Delete_146915", value: "Delete", comment: "Irodori and AI interface"),style:.destructive){[weak self] _ in self?.applyMaintenance(expected,speakerID:nil)})
            showEditor(alert)
        }catch{maintenanceError(error)}
    }
    fileprivate func deletePeople(_ ids:Set<String>, completed:@escaping ()->Void) {
        guard !ids.isEmpty else { return }
        do {
            let expected = try RealmUtil.RealmBlock { realm -> Result<[ManualPersonMaintenance.Preview],Error> in
                Result { try ManualPersonMaintenance.previewDeletes(realm:realm,novelID:self.novelID,sourceIDs:ids) }
            }.get()
            let message=String(format:NSLocalizedString("Dialogue_BulkDeleteConfirmation",value:"Delete %d characters and return %d dialogue assignments across all chapters to unassigned? The text and voice settings will not be deleted. This cannot be undone.",comment:""),expected.count,expected.reduce(0){$0+$1.assignments.count})
            let alert=UIAlertController(title:NSLocalizedString("Dialogue_BulkDeleteTitle",value:"Delete selected characters?",comment:""),message:message,preferredStyle:.alert)
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:""),style:.cancel))
            alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Delete_146915",value:"Delete",comment:""),style:.destructive){[weak self] _ in
                guard let self else{return}
                let saved=self.write(reportError:{[weak self] in self?.maintenanceError($0)}){realm in
                    try ManualPersonMaintenance.applyDeletes(realm:realm,expected:expected)
                }
                if saved {self.selected=[];completed()}
            })
            showEditor(alert)
        } catch { maintenanceError(error) }
    }
    private func mergePerson(_ source:Person) {
        let choices=people.filter{$0.id != source.id}.map{($0.id,$0.name)}
        let picker=ManualPersonMergeTargetPicker(rows:choices){[weak self] target in
            guard let self else{return}
            do {
                let expected: ManualPersonMaintenance.Preview
                #if DEBUG && targetEnvironment(simulator)
                if self.isIsolatedPreview {
                    guard let actions=self.isolatedMergeActions else{return}
                    expected=try actions.preview(source.id,target)
                } else {
                    expected=try self.standardMergePreview(source:source.id,target:target)
                }
                #else
                expected=try self.standardMergePreview(source:source.id,target:target)
                #endif
                if expected.voiceChoices.count>1 {
                    let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Voice_to_use_after_merging", value: "Voice to use after merging", comment: "Irodori and AI interface"),message:NSLocalizedString("IrodoriL10n_Both_characters_have_voices_Choose_which_voice_to_keep", value: "Both characters have voices. Choose which voice to keep.", comment: "Irodori and AI interface"),preferredStyle:.alert)
                    for id in expected.voiceChoices {
                        let title = self.isIsolatedPreview ? self.voiceLabel(id) :
                            RealmUtil.RealmBlock{RealmSpeakerSetting.SearchFromWith(realm:$0,name:id)?.displayTitle ?? id}
                        alert.addAction(UIAlertAction(title:title,style:.default){[weak self] _ in self?.confirmMerge(expected,speakerID:id)})
                    };alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));showEditor(alert)
                }else{confirmMerge(expected,speakerID:expected.voiceChoices.first ?? "")}
            }catch{maintenanceError(error)}
        }
        navigationController?.pushViewController(picker,animated:true)
    }
    private func standardMergePreview(source:String,target:String)throws->ManualPersonMaintenance.Preview {
        try RealmUtil.RealmBlock{realm -> Result<ManualPersonMaintenance.Preview,Error> in
            Result{try ManualPersonMaintenance.preview(realm:realm,novelID:self.novelID,sourceID:source,targetID:target)}
        }.get()
    }
    private func confirmMerge(_ expected:ManualPersonMaintenance.Preview,speakerID:String) {
        let alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Merge_characters", value: "Merge characters?", comment: "Irodori and AI interface"),message:String(format: NSLocalizedString("IrodoriL10n_Merge_into_Dialogue_assignments_across_all_chapters_names_and_aliase", value: "Merge %@ into %@. Dialogue assignments across all chapters (%@), names, and aliases will be transferred. The text will not change. This cannot be undone.", comment: "Irodori and AI interface"), String(describing: expected.source.name), String(describing: expected.target?.name ?? ""), String(describing: expected.assignments.count)),preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Merge", value: "Merge", comment: "Irodori and AI interface"),style:.default){[weak self] _ in self?.applyMaintenance(expected,speakerID:speakerID)});showEditor(alert)
    }
    private func applyMaintenance(_ expected:ManualPersonMaintenance.Preview,speakerID:String?) {
        #if DEBUG && targetEnvironment(simulator)
        if isIsolatedPreview {
            guard let actions=isolatedMergeActions,let speakerID,expected.novelID==novelID else{return}
            do {
                try actions.commit(expected,speakerID)
                refreshMetadata(force:true)
                if let screen=navigationController?.viewControllers.last(where:{$0 is ManualDialoguePeopleViewController}) {
                    navigationController?.popToViewController(screen,animated:true)
                }
            } catch {
                let alert=UIAlertController(title:"統合できませんでした",
                    message:"人物の情報が変更されたか、先に別の統合が確定しました。変更は加えていません。最新の情報を受信してから、もう一度選び直してください。",preferredStyle:.alert)
                alert.addAction(UIAlertAction(title:"OK",style:.default))
                showEditor(alert)
            }
            return
        }
        #endif
        var error:Error?
        let saved=write{realm in do{try ManualPersonMaintenance.apply(realm:realm,expected:expected,speakerID:speakerID)}catch let caught{error=caught}}
        if let error{maintenanceError(error);return};guard saved else{return}
        selected=[]
        if let peopleScreen=navigationController?.viewControllers.first(where:{$0 is ManualDialoguePeopleViewController}) {navigationController?.popToViewController(peopleScreen,animated:true)}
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
    private func chooseVoice(person: Person, assignAfterSelection:Bool=false) {
        let picker = SpeakerSelectionViewController(style: .insetGrouped)
        picker.personName = person.name; picker.selectedID = person.speakerID; picker.showRecents = true; picker.allowedIDs = Set(voices.map { $0.0 })
        let page = chapterNumber, hash = contentHash
        picker.onSelect = { [weak self] id in
            guard let self else {return}
            if self.batchDraft?.newPeople.contains(where:{$0.id==person.id})==true,let context=self.batchReviewContext{do{try context.setVoice(person.id,voice:id);self.refreshMetadata(force:true)}catch{self.maintenanceError(error)};return}
            let saved = self.write { realm in
                if let stored = realm.object(ofType: RealmManualDialoguePerson.self, forPrimaryKey: person.id), !stored.isDeleted,stored.aiReviewState != AIAnalysisRealmStore.rejectedState {
                    stored.speakerID = id; stored.updatedDate = Date()
                    if stored.aiReviewState == AIAnalysisRealmStore.pendingState {stored.aiReviewState=""}
                }
            }
            if saved,assignAfterSelection,self.chapterNumber == page,self.contentHash == hash {
                self.assign(kind:"person",personID:person.id)
            }
        }
        navigationController?.pushViewController(picker, animated: true)
    }
    @objc fileprivate func chooseNovelDefaultSpeaker() {
        let picker = SpeakerSelectionViewController(style: .insetGrouped)
        picker.selectedID = RealmUtil.RealmBlock { realm in RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.defaultSpeakerWith(realm: realm)?.name }
        picker.onSelect = { [weak self] id in self?.write { realm in
            guard let self, let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID) else { return }
            novel.defaultSpeakerID = id
        } }
        navigationController?.pushViewController(picker, animated: true)
    }
    private func audition(_ voice: SpeakerSetting, id: String) {
        preview.toggle(id: id, voice: voice, text: NSLocalizedString("IrodoriL10n_Hello_I_will_read_aloud_with_this_voice", value: "Hello. I will read aloud with this voice.", comment: "Irodori and AI interface"))
    }
    fileprivate func observePeopleAudition(_ changed: @escaping () -> Void) { preview.changed = changed }
    fileprivate func configurePeoplePreview(_ button: UIButton, index: Int?, label: String) {
        let id = index.flatMap { people.indices.contains($0) ? "person:" + people[$0].id : nil } ?? "narration"
        SpeakerAuditionAppearance.configure(button, id: id, activeID: preview.activeID, name: label)
    }
    @objc private func assignSelected() {
        guard !selected.isEmpty else { return }
        if batchMode{assignBatchSelected();return}
        let title = String(format: NSLocalizedString("IrodoriL10n_Assign_to_selected_dialogue", value: "Assign to selected dialogue (%@)", comment: "Irodori and AI interface"), String(describing: selected.count))
        #if DEBUG && targetEnvironment(simulator)
        if isEditableIsolatedTrial {
            let rows = people.map { person in
                DialogueAssignmentPicker.Row(title: person.name, image: nil) { [weak self] in self?.assign(kind: "person", personID: person.id) }
            }
            let clear = DialogueAssignmentPicker.Row(title: NSLocalizedString("IrodoriL10n_Clear_return_to_unassigned", value: "Clear (return to unassigned)", comment: ""), image: nil) { [weak self] in self?.assign(kind: nil) }
            let picker = DialogueAssignmentPicker(title: title, groups: [rows, [clear]]) { [weak self] action in
                self?.dismiss(animated: true) { action?() }
            }
            let host = UIHostingController(rootView: picker); host.modalPresentationStyle = .pageSheet
            present(host, animated: true)
            return
        }
        #endif
        let defaultRow = DialogueAssignmentPicker.Row(title: NSLocalizedString("IrodoriL10n_Default_dialogue_voice_explicit", value: "Default dialogue voice (explicit)", comment: "Irodori and AI interface"), image: nil) { [weak self] in self?.assign(kind: "normal") }
        let recentKey = "ManualDialogue.recentPeople." + AIAnalysisSnapshot.digest(novelID)
        func personRow(_ person: Person, recent: Bool) -> DialogueAssignmentPicker.Row {
            let label = recent ? NSLocalizedString("Dialogue_RecentPerson", value: "Recent: ", comment: "") + person.name
                : person.name
            return .init(title: label, image: ManualDialogueAvatar.image(personID: person.id, style: person.avatar)) { [weak self] in
                self?.assign(kind: "person", personID: person.id)
            }
        }
        let recents = (UserDefaults.standard.stringArray(forKey: recentKey) ?? []).compactMap { peopleByID[$0] }.map { personRow($0, recent: true) }
        let add = DialogueAssignmentPicker.Row(title: NSLocalizedString("IrodoriL10n_Add_character_8571bd", value: "Add character", comment: ""), image: nil) { [weak self] in self?.addPersonForSelection() }
        let voice = DialogueAssignmentPicker.Row(title: NSLocalizedString("SpeakerPicker_Title", comment: ""), image: nil) { [weak self] in
            guard let self else { return }
            let expectedHash = self.contentHash, expectedChapter = self.chapterNumber
            let picker = SpeakerSelectionViewController(style: .insetGrouped); picker.showRecents = true; picker.allowedIDs = Set(self.voices.map { $0.0 })
            picker.onSelect = { [weak self] id in
                guard let self, self.contentHash == expectedHash, self.chapterNumber == expectedChapter else { return }
                self.assign(kind: "speaker", speakerID: id)
            }
            self.navigationController?.pushViewController(picker, animated: true)
        }
        let clear = DialogueAssignmentPicker.Row(title: NSLocalizedString("IrodoriL10n_Clear_return_to_unassigned", value: "Clear (return to unassigned)", comment: "Irodori and AI interface"), image: nil) { [weak self] in self?.assign(kind: nil) }
        let picker = DialogueAssignmentPicker(title: title, groups: [[defaultRow], recents, [add] + people.map { personRow($0, recent: false) }, [voice, clear]]) { [weak self] action in
            self?.dismiss(animated: true) {
                if let action { action() }
                else if let self, UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(notification: .layoutChanged, argument: self.assignButton)
                }
            }
        }
        let host = UIHostingController(rootView: picker)
        host.modalPresentationStyle = .pageSheet
        present(host, animated: true)
    }
    private func assignBatchSelected(){
        guard ruleReady,let draft=batchDraft,!selected.isEmpty else{return}
        let title=String(format:NSLocalizedString("IrodoriL10n_Assign_to_selected_dialogue",value:"Assign to selected dialogue (%@)",comment:""),String(selected.count))
        let provisional=Set(draft.newPeople.map(\.id))
        let rows=people.filter{draft.isAccepted($0.id)}.map{person in
            DialogueAssignmentPicker.Row(title:person.name+(provisional.contains(person.id) ? " · "+NSLocalizedString("Dialogue_AICandidate",value:"AI candidate",comment:""):""),image:ManualDialogueAvatar.image(personID:person.id,style:person.avatar)){[weak self] in self?.assign(kind:"person",personID:person.id)}
        }
        let hold=DialogueAssignmentPicker.Row(title:NSLocalizedString("AIBatch_HoldDialogue",value:"Put on hold",comment:""),image:nil){[weak self] in self?.assign(kind:nil)}
        let picker=DialogueAssignmentPicker(title:title,groups:[rows,[hold]]){[weak self] action in self?.dismiss(animated:true){action?()}}
        let host=UIHostingController(rootView:picker);host.modalPresentationStyle = .pageSheet;present(host,animated:true)
    }
    private func addPersonForSelection() {
        guard let navigation = navigationController else {return}
        let screen = DialogueNewPersonForm { [weak self,weak navigation] raw,withVoice in
            guard let self,let navigation,let name=try? CharacterAliases.name(raw) else {return}
            let person=RealmManualDialoguePerson()
            person.novelID=self.novelID
            person.name=name
            guard self.write({$0.add(person)}) else {return}
            navigation.popViewController(animated:false)
            if withVoice,let entry=self.peopleByID[person.id] {
                self.chooseVoice(person:entry,assignAfterSelection:true)
            } else {
                self.assign(kind:"person",personID:person.id)
            }
        }
        navigation.pushViewController(UIHostingController(rootView:screen),animated:true)
    }
    private func assign(kind: String?, personID: String = "", speakerID: String = "") {
        assignRanges(selected, kind: kind, personID: personID, speakerID: speakerID)
    }
    private func assignRanges(_ indices: Set<Int>, kind: String?, personID: String = "", speakerID: String = "") {
        guard !loading, ruleReady, let document else { return }
        if let context=batchReviewContext{
            guard kind==nil || kind=="person",let page=batchDraft?.pages.first(where:{$0.chapter==chapterNumber}) else{return}
            let valid=indices.filter{candidates.indices.contains($0)};let ranges=Set(valid.map{candidates[$0].range})
            let ids=Set(page.source.quotes.filter{ranges.contains($0.range)}.map(\.id));guard ids.count==valid.count,!ids.isEmpty else{return}
            do{try context.revise(chapter:chapterNumber,quotes:ids,personID:kind==nil ? nil:personID);selected=[];navigationState.rememberTargets(chapter:chapterNumber,document:document,indices:valid);refreshMetadata(force:true);savePosition();restoreAccessibilityFocus(to:valid)}catch{maintenanceError(error)}
            return
        }
        let validIndices = indices.filter { candidates.indices.contains($0) }
        guard !validIndices.isEmpty else { return }
        let ranges = validIndices.map { candidates[$0].range }
        #if DEBUG && targetEnvironment(simulator)
        if isIsolatedPreview {
            guard let callback = isolatedTrialAssignment, kind == nil || kind == "person" else { return }
            do {
                try callback(chapterNumber, contentHash, ranges, kind == nil ? nil : personID)
                navigationState.rememberTargets(chapter: chapterNumber, document: document, indices: validIndices)
                clearSelectedDialogues(announce: false); refreshIsolatedPreview()
                restoreAccessibilityFocus(to: validIndices)
            } catch { maintenanceError(error) }
            return
        }
        #endif
        let superseded = Set((aiReview?.snapshot.quotes ?? []).filter { ranges.contains($0.range) }.map(\.id))
        var actuallyApplied=false
        let succeeded = write { realm in
            guard DialogueRuleStore.configured(realm: realm, novelID: novelID) == document.rule else { return }
            if kind == "person" {
                guard let person=realm.object(ofType:RealmManualDialoguePerson.self,forPrimaryKey:personID),!person.isDeleted,person.aiReviewState != AIAnalysisRealmStore.rejectedState,person.novelID==self.novelID else{return}
                if person.aiReviewState == AIAnalysisRealmStore.pendingState {person.aiReviewState="";person.updatedDate=Date()}
            }
            if kind==nil {
                try ManualDialogueStore.clearDialogueRanges(realm:realm,novelID:novelID,chapter:chapterNumber,hash:contentHash,ranges:ranges)
                actuallyApplied=true
                return
            }
            actuallyApplied=true
            guard let kind else { return }
            try ManualDialogueStore.setDialogueRanges(realm: realm, novelID: novelID, chapter: chapterNumber,
                hash: contentHash, ranges: ranges, kind: kind, personID: personID, speakerID: speakerID)
        }
        if succeeded && actuallyApplied {
            if kind == "person" {
                let key = "ManualDialogue.recentPeople." + AIAnalysisSnapshot.digest(novelID)
                let recent = UserDefaults.standard.stringArray(forKey:key) ?? []
                UserDefaults.standard.set(Array(([personID]+recent.filter{$0 != personID}).prefix(3)),forKey:key)
            }
            removeAICandidates(superseded)
            navigationState.rememberTargets(chapter: chapterNumber, document: document, indices: validIndices)
            clearSelectedDialogues(announce: false); savePosition(); metadataChanged?()
            if UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(notification: .announcement, argument: String(format: NSLocalizedString("Dialogue_AccessibilityAppliedCount", value: "Updated assignments for %d dialogues", comment: ""), validIndices.count))
            }
            restoreAccessibilityFocus(to: validIndices)
        }
    }
    fileprivate func openSpeakerSettings() {
        savePosition()
        navigationController?.pushViewController(SpeakerSettingsViewController(), animated: true)
    }
    fileprivate func returnedToPeople() { refreshMetadata() }
}

private struct DialogueAssignmentPicker: View {
    struct Row: Identifiable {
        let id = UUID()
        let title: String
        let image: UIImage?
        let action: () -> Void
    }
    let title: String
    let groups: [[Row]]
    let finish: ((() -> Void)?) -> Void

    var body: some View {
        NavigationView {
            List {
                ForEach(groups.indices, id: \.self) { index in
                    if !groups[index].isEmpty {
                        Section {
                            ForEach(groups[index]) { row in
                                Button { finish(row.action) } label: {
                                    HStack(spacing: 12) {
                                        if let image = row.image {
                                            Image(uiImage: image).resizable().frame(width: 42, height: 42)
                                                .accessibilityHidden(true)
                                        }
                                        Text(row.title)
                                    }
                                }
                                .accessibilityLabel(row.title)
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "")) { finish(nil) }
                }
            }
        }.navigationViewStyle(.stack)
    }
}

private struct DialogueNewPersonForm:View {
    @State private var name = ""
    let create:(String,Bool)->Void
    var body:some View {
        Form {
            TextField(NSLocalizedString("IrodoriL10n_Character_name",value:"Character name",comment:""),text:$name)
                .accessibilityIdentifier("ManualDialoguePersonName")
            Section {
                Button(NSLocalizedString("Dialogue_AddAndChooseVoice",value:"Add and choose a voice",comment:"")) {create(name,true)}
                    .accessibilityIdentifier("ManualDialogueAddAndChooseVoice")
                Button(NSLocalizedString("Dialogue_AssignWithoutVoice",value:"Assign without a voice",comment:"")) {create(name,false)}
            }.disabled((try? CharacterAliases.name(name)) == nil)
        }.navigationTitle(NSLocalizedString("IrodoriL10n_Add_character_8571bd",value:"Add character",comment:""))
    }
}

private final class ManualDraftVoiceRowIdentity:UIStackView {
    var activateVoice:(()->Void)?
    override func accessibilityActivate()->Bool {
        guard let activateVoice else{return false};activateVoice();return true
    }
}

private final class ManualDialoguePeopleViewController: UITableViewController {
    weak var editor: ManualDialogueViewController?
    var avatarFocusIndex: Int?
    private var selectingForDeletion = false
    private var deletionIDs = Set<String>()
    private var deleteItem: UIBarButtonItem?
    private var backgroundToken: NSObjectProtocol?
    deinit { if let backgroundToken { NotificationCenter.default.removeObserver(backgroundToken) } }
    override func viewDidLoad() {
        super.viewDidLoad(); title = NSLocalizedString("IrodoriL10n_Characters_and_voices", value: "Characters and voices", comment: "Irodori and AI interface")
        tableView.accessibilityIdentifier = "ManualDialoguePeople"
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 64
        updateNavigation()
        editor?.observePeopleAudition { [weak self] in self?.syncPreviewButtons() }
        backgroundToken = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.editor?.stopPeopleAudition() }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated); navigationController?.setToolbarHidden(!selectingForDeletion, animated: animated)
        editor?.returnedToPeople(); refreshPeopleRows()
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let index = avatarFocusIndex else { return }
        avatarFocusIndex = nil
        guard UIAccessibility.isVoiceOverRunning, index < tableView.numberOfRows(inSection: 0) else { return }
        let path = IndexPath(row: index, section: 0)
        if tableView.cellForRow(at: path) == nil { tableView.scrollToRow(at: path, at: .middle, animated: false) }
        if let button = SpeakerAuditionAppearance.buttons(in: tableView.cellForRow(at: path).map{$0.accessoryView ?? $0.contentView})
            .first(where: { $0.accessibilityIdentifier == "ManualPersonAvatar-\(index)" }) {
            UIAccessibility.post(notification: .layoutChanged, argument: button)
        }
    }
    @objc private func inferPeople(){editor?.openAIAnalysis(mode:.people)}
    @objc private func addPerson() { editor?.addPerson() }
    @objc private func stopPreview() { editor?.stopPeopleAudition() }
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated); editor?.stopPeopleAudition()
        if selectingForDeletion && isMovingFromParent { selectingForDeletion=false; deletionIDs.removeAll(); navigationController?.setToolbarHidden(true,animated:animated) }
    }
    private func updateNavigation() {
        navigationItem.prompt=editor?.isBatchReview==true ? NSLocalizedString("AIBatch_ReviewDraft",value:"AI draft — not applied",comment:""):nil
        if editor?.isIsolatedCastTrial == true {
            navigationItem.rightBarButtonItems=[];toolbarItems=nil
            return
        }
        if selectingForDeletion {
            let done = UIBarButtonItem(title:NSLocalizedString("IrodoriVoice_DoneEditing",value:"Done",comment:""),style:.plain,target:self,action:#selector(toggleDeletionMode))
            done.accessibilityIdentifier="ManualPeopleEdit"
            navigationItem.rightBarButtonItems=[done]
            let remove=UIBarButtonItem(title:"",style:.plain,target:self,action:#selector(confirmDeletion))
            remove.tintColor = .systemRed; remove.accessibilityIdentifier="ManualPeopleDelete"
            deleteItem=remove
            toolbarItems=[UIBarButtonItem(barButtonSystemItem:.flexibleSpace,target:nil,action:nil),remove]
            navigationController?.setToolbarHidden(false,animated:false)
            updateDeleteItem()
        } else {
            // A single compact custom view prevents three bar items from
            // overflowing on narrow iPhones; every button still has a 44pt target.
            let ai=UIButton(type:.system);ai.setTitle("AI",for:.normal)
            ai.accessibilityLabel=NSLocalizedString("IrodoriL10n_Ask_AI_for_character_dictionary_suggestions",value:"Ask AI for character dictionary suggestions",comment:"");ai.accessibilityIdentifier="ManualPeopleAI"
            ai.addTarget(self,action:#selector(inferPeople),for:.touchUpInside)
            let edit=UIButton(type:.system);edit.setTitle(NSLocalizedString("IrodoriVoice_EditList",value:"Edit",comment:""),for:.normal)
            edit.accessibilityIdentifier="ManualPeopleEdit";edit.addTarget(self,action:#selector(toggleDeletionMode),for:.touchUpInside)
            let add=UIButton(type:.system);add.setImage(UIImage(systemName:"plus"),for:.normal)
            add.accessibilityLabel=NSLocalizedString("Dialogue_AddPersonAccessibility",value:"Add character",comment:"");add.accessibilityIdentifier="ManualPeopleAdd"
            add.addTarget(self,action:#selector(addPerson),for:.touchUpInside)
            let stack=UIStackView(arrangedSubviews:[ai,edit,add]);stack.axis = .horizontal;stack.distribution = .fillProportionally
            for button in [ai,edit,add] { button.widthAnchor.constraint(greaterThanOrEqualToConstant:44).isActive=true;button.heightAnchor.constraint(equalToConstant:44).isActive=true }
            stack.frame.size=CGSize(width:144,height:44)
            navigationItem.rightBarButtonItems=[UIBarButtonItem(customView:stack)]
            deleteItem=nil;toolbarItems=nil;navigationController?.setToolbarHidden(true,animated:false)
        }
    }
    private func updateDeleteItem() {
        let count=deletionIDs.count
        deleteItem?.title=String(format:NSLocalizedString("Dialogue_BulkDeleteCount",value:"Delete characters (%d)",comment:""),count)
        deleteItem?.isEnabled=count>0
    }
    fileprivate func refreshPeopleRows() {
        deletionIDs.formIntersection(Set(editor?.peopleIDs() ?? []))
        tableView.reloadData(); updateDeleteItem()
    }
    @objc private func toggleDeletionMode() {
        editor?.stopPeopleAudition(); selectingForDeletion.toggle(); deletionIDs.removeAll()
        updateNavigation(); refreshPeopleRows()
    }
    @objc private func confirmDeletion() {
        refreshPeopleRows()
        guard selectingForDeletion,!deletionIDs.isEmpty else {return}
        editor?.deletePeople(deletionIDs){[weak self] in
            guard let self else{return}
            self.selectingForDeletion=false;self.deletionIDs.removeAll();self.updateNavigation();self.refreshPeopleRows()
        }
    }
    override func numberOfSections(in tableView: UITableView) -> Int { if editor?.isIsolatedCastTrial == true{return 1};if editor?.existingVoiceDraftRows().isEmpty == false{return 5};return editor?.rejectedDraftPeople().isEmpty == false ? 4:3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 4 ? editor?.existingVoiceDraftRows().count ?? 0 : section == 3 ? editor?.rejectedDraftPeople().count ?? 0 : section == 0 ? editor?.peopleRows().count ?? 0 : section == 1 ? 3 : editor?.staleRows().count ?? 0
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if section==4{return NSLocalizedString("AIBatch_ExistingVoices",value:"Voice suggestions for registered characters",comment:"")}
        if section==3{return editor?.rejectedDraftPeople().isEmpty == false ? NSLocalizedString("AIBatch_RejectedCandidates",value:"Rejected candidates",comment:""):nil}
        return section == 0 ? NSLocalizedString("IrodoriL10n_Characters_names_voices_previews", value: "Characters (names, voices, previews)", comment: "Irodori and AI interface") : section == 1 ? NSLocalizedString("IrodoriL10n_Voice_settings", value: "Voice settings", comment: "Irodori and AI interface") : (editor?.staleRows().isEmpty == false ? NSLocalizedString("DialogueRule_Inactive", value: "Inactive assignments — review required", comment: "") : nil)
    }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 1 ? NSLocalizedString("SpeakerPicker_DefaultExplanation", comment: "") : nil
    }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0; cell.detailTextLabel?.numberOfLines = 0; cell.accessoryType = .disclosureIndicator
        if path.section==4,let rows=editor?.existingVoiceDraftRows(),rows.indices.contains(path.row) {
            let suggestion=rows[path.row]
            cell.textLabel?.text=suggestion.name;cell.detailTextLabel?.text=suggestion.voice
            let accept=UISwitch();accept.isOn=suggestion.accepted
            accept.accessibilityIdentifier="AIBatchVoiceOnly-"+suggestion.id
            accept.accessibilityLabel=NSLocalizedString("IrodoriL10n_Accept_only_this_character_s_voice",value:"Accept only this character's voice",comment:"")+" "+suggestion.name
            accept.addAction(UIAction{[weak self,weak accept] _ in
                guard let accept else{return};self?.editor?.toggleExistingVoiceDraft(suggestion.id,accepted:accept.isOn)
            },for:.valueChanged)
            cell.accessoryType = .none;cell.accessoryView=accept;cell.selectionStyle = .none
            return cell
        }
        if path.section==3,let rejected=editor?.rejectedDraftPeople()[path.row] {
            cell.textLabel?.text=rejected.name
            let restore=UIButton(type:.system);restore.setTitle(NSLocalizedString("AIBatch_RestoreCandidate",value:"Restore",comment:""),for:.normal)
            restore.frame.size=CGSize(width:56,height:44);restore.titleLabel?.adjustsFontSizeToFitWidth=true;restore.titleLabel?.minimumScaleFactor=0.75;restore.accessibilityIdentifier="AIBatchRestoreCandidate-"+rejected.id
            restore.accessibilityLabel=String(format:NSLocalizedString("AIBatch_RestoreCandidateAccessibility",value:"Restore %@ to AI candidates",comment:""),rejected.name)
            restore.addAction(UIAction{[weak self] _ in self?.editor?.restoreDraftPerson(rejected.id)},for:.touchUpInside)
            cell.accessoryType = .none;cell.accessoryView=restore;cell.selectionStyle = .none
            return cell
        }
        if path.section == 0, let row = editor?.peopleRows()[path.row] {
            cell.textLabel?.text = row.0; cell.detailTextLabel?.text = row.1
            cell.imageView?.image = editor?.peopleAvatar(path.row)?.withRenderingMode(.alwaysOriginal)
            cell.imageView?.backgroundColor = editor?.hasCustomAvatar(path.row) == true ? .clear : .white
            cell.imageView?.layer.cornerRadius = editor?.hasCustomAvatar(path.row) == true ? 0 : 5
            cell.imageView?.clipsToBounds = true
            cell.imageView?.isAccessibilityElement = false
            cell.imageView?.accessibilityElementsHidden = true
            if let accepted=editor?.batchPersonAccepted(path.row) {
                return candidateCell(at:path,row:row,accepted:accepted)
            }
            if selectingForDeletion, let ids=editor?.peopleIDs(),ids.indices.contains(path.row) {
                let id=ids[path.row], selected=deletionIDs.contains(id)
                let icon=UIImageView(image:UIImage(systemName:selected ? "checkmark.circle.fill" : "circle"))
                icon.tintColor = .systemBlue;icon.frame.size=CGSize(width:24,height:24);icon.isAccessibilityElement=false
                cell.accessoryView=icon;cell.accessoryType = .none
                cell.accessibilityIdentifier="ManualPersonSelect-\(id)"
                cell.accessibilityLabel=[row.0,row.1].filter{!$0.isEmpty}.joined(separator:", ")
                cell.accessibilityTraits = selected ? [.button,.selected] : [.button]
                return cell
            }
            if editor?.isIsolatedCastTrial == true {
                cell.accessoryType = .disclosureIndicator
                return cell
            }
            let actions=personControls(index:path.row,name:row.0)
            cell.accessoryView = actions
        }
        else if path.section == 1, path.row == 2 {
            cell.textLabel?.text = NSLocalizedString("DialogueRule_Entry", value: "Dialogue detection rule", comment: "")
            cell.accessibilityIdentifier = "ManualDialogueRule"
        }
        else if path.section == 1 {
            cell.textLabel?.text = path.row == 0 ? NSLocalizedString("SpeakerPicker_Narration", comment: "") : NSLocalizedString("IrodoriL10n_Create_or_edit_speech_settings", value: "Create or edit speech settings", comment: "Irodori and AI interface")
            cell.accessibilityIdentifier = path.row == 0 ? "ManualDialogueDefaultSpeaker" : "ManualDialogueSpeakerSettings"
            if path.row == 0 {
                cell.detailTextLabel?.text = editor?.novelDefaultSpeakerLabel()
                cell.accessoryView = previewButton(identifier: "ManualNarrationPreview", label: NSLocalizedString("SpeakerPicker_Narration", comment: "")) { [weak self] in self?.editor?.auditionNarration() }
                if let button = cell.accessoryView as? UIButton { editor?.configurePeoplePreview(button, index: nil, label: NSLocalizedString("SpeakerPicker_Narration", comment: "")) }
            }
        }
        else { cell.textLabel?.text = editor?.staleRows()[path.row]; cell.detailTextLabel?.text = NSLocalizedString("DialogueRule_InactiveHelp", value: "The text or detection rule no longer matches this assignment. It is kept but not applied. Restoring the matching text and rule reactivates it. Tap to delete the record.", comment: "") }
        if selectingForDeletion && path.section != 0 {
            cell.selectionStyle = .none; cell.isUserInteractionEnabled = false
            cell.textLabel?.textColor = .secondaryLabel
            cell.accessoryView?.isUserInteractionEnabled = false
        }
        return cell
    }
    private func syncPreviewButtons() {
        for cell in tableView.visibleCells {
            guard let path = tableView.indexPath(for: cell) else { continue }
            if path.section == 0, let rows = editor?.peopleRows(), rows.indices.contains(path.row) {
                for button in SpeakerAuditionAppearance.buttons(in: cell.accessoryView ?? cell.contentView) where button.accessibilityIdentifier?.hasPrefix("ManualPersonPreview-") == true { editor?.configurePeoplePreview(button, index: path.row, label: rows[path.row].0) }
            } else if path.section == 1, path.row == 0, let button = cell.accessoryView as? UIButton { editor?.configurePeoplePreview(button, index: nil, label: NSLocalizedString("SpeakerPicker_Narration", comment: "")) }
        }
    }
    private func previewButton(identifier: String, label: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system); button.setImage(UIImage(systemName: "play.circle"), for: .normal); button.frame.size = CGSize(width: 44, height: 44)
        button.accessibilityIdentifier = identifier; button.accessibilityLabel = NSLocalizedString("SpeakerPicker_Audition", comment: "") + " " + label
        button.addAction(UIAction { _ in action() }, for: .touchUpInside); return button
    }
    private func personControls(index:Int,name:String)->UIStackView {
            let preview = previewButton(identifier: "ManualPersonPreview-" + String(index), label: name) { [weak self] in self?.editor?.auditionPerson(index) }
            editor?.configurePeoplePreview(preview, index: index, label: name)
            let rename = previewButton(identifier: "ManualPersonRename-" + String(index), label: name) { [weak self] in self?.editor?.renamePerson(index) }
            rename.setImage(UIImage(systemName: "pencil"), for: .normal)
            rename.accessibilityLabel = NSLocalizedString("IrodoriPeople_Rename", comment: "") + " " + name
            let avatar = previewButton(identifier: "ManualPersonAvatar-" + String(index), label: name) { [weak self] in self?.editor?.editAvatar(index) }
            avatar.setImage(UIImage(systemName: "paintbrush"), for: .normal)
            avatar.accessibilityLabel = NSLocalizedString("Dialogue_AvatarEdit", value: "Edit character icon", comment: "") + " " + name
            let actions = UIStackView(arrangedSubviews: [avatar, rename, preview])
            actions.axis = .horizontal
            actions.frame.size = CGSize(width: 132, height: 44)
            avatar.widthAnchor.constraint(equalToConstant: 44).isActive = true
            preview.widthAnchor.constraint(equalToConstant: 44).isActive = true; rename.widthAnchor.constraint(equalToConstant: 44).isActive = true
        return actions
    }
    private func candidateCell(at path:IndexPath,row:(String,String),accepted:Bool)->UITableViewCell {
        let cell=UITableViewCell(style:.default,reuseIdentifier:nil),index=path.row
        cell.backgroundColor=UIColor.systemBlue.withAlphaComponent(0.09)
        cell.isAccessibilityElement=false
        let identifier=editor?.peopleIDs()[index] ?? String(index)
        cell.accessibilityIdentifier="AIBatchReviewPerson-"+identifier
        func label(_ value:String,_ style:UIFont.TextStyle)->UILabel {
            let label=UILabel();label.text=value;label.font = .preferredFont(forTextStyle:style)
            label.adjustsFontForContentSizeCategory=true;label.numberOfLines=0
            return label
        }
        let name=label(row.0,.body),voice=label(row.1,.subheadline)
        voice.textColor = .secondaryLabel
        let image=UIImageView(image:editor?.peopleAvatar(index)?.withRenderingMode(.alwaysOriginal))
        image.contentMode = .scaleAspectFit;image.isAccessibilityElement=false
        NSLayoutConstraint.activate([image.widthAnchor.constraint(equalToConstant:36),image.heightAnchor.constraint(equalToConstant:36)])
        let text=UIStackView(arrangedSubviews:[name,voice]);text.axis = .vertical
        let identity=ManualDraftVoiceRowIdentity(arrangedSubviews:[image,text]);identity.activateVoice={[weak self] in self?.editor?.peopleAction(index)};identity.axis = .horizontal;identity.alignment = .center;identity.spacing=8
        identity.isAccessibilityElement=true;identity.accessibilityLabel=[row.0,row.1].filter{!$0.isEmpty}.joined(separator:", ")
        identity.accessibilityTraits = .button;identity.accessibilityIdentifier="AIBatchReviewVoice-"+identifier
        let controls=personControls(index:index,name:row.0)
        let header=UIStackView(arrangedSubviews:[identity,controls])
        header.axis=traitCollection.preferredContentSizeCategory.isAccessibilityCategory ? .vertical:.horizontal
        header.alignment=header.axis == .horizontal ? .center:.leading
        header.spacing=8
        let status=NSLocalizedString(accepted ? "AIBatch_ReviewAccepted":"AIBatch_ReviewRejected",value:accepted ? "Accepted":"Not accepted",comment:"")
        let badge=NSLocalizedString("Dialogue_AICandidate",value:"AI candidate",comment:"")+" · "+status
        let statusText=label(badge,.subheadline);statusText.accessibilityIdentifier="AIBatchReviewStatus-"+identifier
        let reject=UIButton(type:.system)
        reject.setTitle(NSLocalizedString("AIBatch_ReviewRejected",value:"Not accepted",comment:""),for:.normal)
        reject.accessibilityIdentifier="AIBatchRejectCandidate-"+identifier
        reject.accessibilityLabel=(reject.title(for:.normal) ?? "")+" "+row.0
        reject.addAction(UIAction{[weak self] _ in self?.editor?.rejectDraftPerson(index)},for:.touchUpInside)
        NSLayoutConstraint.activate([reject.widthAnchor.constraint(greaterThanOrEqualToConstant:44),reject.heightAnchor.constraint(equalToConstant:44)])
        let strip=UIStackView(arrangedSubviews:[statusText,reject]);strip.axis = .horizontal;strip.alignment = .center
        let details=[editor?.batchPersonEvidence(index),editor?.batchVoiceDescription(index)].compactMap{$0}.filter{!$0.isEmpty}.joined(separator:"\n")
        let column=UIStackView(arrangedSubviews:[header,strip])
        if !details.isEmpty {column.addArrangedSubview(label(details,.footnote))}
        column.axis = .vertical;column.spacing=4;column.translatesAutoresizingMaskIntoConstraints=false
        cell.contentView.addSubview(column)
        let margins=cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([column.topAnchor.constraint(equalTo:margins.topAnchor),column.bottomAnchor.constraint(equalTo:margins.bottomAnchor),column.leadingAnchor.constraint(equalTo:margins.leadingAnchor),column.trailingAnchor.constraint(equalTo:margins.trailingAnchor)])
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        if path.section==0,editor?.batchPersonAccepted(path.row) != nil{if !selectingForDeletion,editor?.batchCanEditPerson(path.row)==true{editor?.peopleAction(path.row)};return}
        if selectingForDeletion {
            guard path.section==0,let ids=editor?.peopleIDs(),ids.indices.contains(path.row) else{return}
            let id=ids[path.row];if !deletionIDs.insert(id).inserted {deletionIDs.remove(id)}
            if let cell=tableView.cellForRow(at:path) {
                let checked=deletionIDs.contains(id)
                (cell.accessoryView as? UIImageView)?.image=UIImage(systemName:checked ? "checkmark.circle.fill" : "circle")
                cell.accessibilityTraits=checked ? [.button,.selected] : [.button]
            }
            updateDeleteItem();return
        }
        if path.section == 0 { if editor?.isIsolatedCastTrial == true {editor?.renamePerson(path.row)}else{editor?.peopleAction(path.row)} }
        else if path.section == 1 { if path.row == 0 { editor?.chooseNovelDefaultSpeaker() } else if path.row == 1 { editor?.openSpeakerSettings() } else { editor?.openRuleSettings() } }
        else if path.section==2 { editor?.removeStale(path.row) }
    }
    override func tableView(_ tableView:UITableView,willSelectRowAt indexPath:IndexPath)->IndexPath? {
        if indexPath.section==0,editor?.batchPersonAccepted(indexPath.row) != nil{return !selectingForDeletion && editor?.batchCanEditPerson(indexPath.row)==true ? indexPath:nil}
        return selectingForDeletion && indexPath.section != 0 ? nil : indexPath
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
    @MainActor static func root() -> UIViewController {
        RealmUtil.SetIsUseCloudRealm(isUse: false)
        let novelID = "manual-dialogue-ui-test"
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset") {try? AIBatchReviewStore().discard(novelID)}
        RealmUtil.RealmBlock { realm in
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset") {
                RealmUtil.WriteWith(realm:realm){realm in
                    realm.delete(realm.objects(RealmManualDialogueAIPhaseReceipt.self).filter("novelID = %@",novelID))
                }
            }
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
                    let novel = RealmNovel(); novel.dialogueDetectionRuleRaw = ProcessInfo.processInfo.arguments.contains("-DialogueRuleTestingChoose") ? "choose" : "japanese"; novel.novelID = novelID; novel.title = "手動割り当て検証"; novel.type = .UserCreated
                    let id = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: 1)
                    let mergeFixture=ProcessInfo.processInfo.arguments.contains("-ManualDialogueBatchMergeFixture")
                    novel.m_lastChapterStoryID = RealmStoryBulk.CreateUniqueID(novelID: novelID, chapterNumber: mergeFixture ? 3 : 2)
                    novel.m_readingChapterStoryID = id
                    realm.add(novel)
                    let voice = RealmSpeakerSetting(); voice.name = "検証用システム音声"; voice.type = "AVSpeechSynthesizer"
                    if mergeFixture || ProcessInfo.processInfo.arguments.contains("-ManualDialogueOnePagePeopleFixture") {voice.voiceIdentifier="";voice.aiVoiceCandidate=true;voice.aiVoiceFeatures="合成テストの落ち着いた声";voice.aiVoiceBinding=SpeakerAIProfile.binding(voice)}
                    realm.add(voice, update: .modified)
                    let buffered = RealmSpeakerSetting(); buffered.name = "検証用VOICEVOX"; buffered.type = "VOICEVOX"; buffered.voiceIdentifier = "2"
                    realm.add(buffered, update: .modified)
                    let hidden = RealmSpeakerSetting(); hidden.name = "検証用Irodori非対応"; hidden.type = "IRODORI"
                    realm.add(hidden, update: .modified)
                    let prefix = ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingLong") ? String(repeating: "😀検証用の地の文と「長文のセリフを折り返して、人物のアイコンと本文が重ならないことを確認します。二行目以降は本文の幅をすべて使います」です。\n", count: 1200) : ""
                    let completeAI = ProcessInfo.processInfo.arguments.contains("-ManualDialogueAICompletion")
                    let scrollText = ProcessInfo.processInfo.arguments.contains("-ManualDialogueOnePagePeopleFixture") ? "Synthetic Aは答えた。" : ProcessInfo.processInfo.arguments.contains("-ManualDialogueBatchFixture") ? "次郎が登場。" : completeAI ? String(repeating: "合成の地の文。「スクロールを確認するための長い合成セリフです」\n", count: 60) : prefix
                    if completeAI && !ProcessInfo.processInfo.arguments.contains("-ManualDialogueNoCastFixture") {
                        for (id, name) in [("p-a", "Synthetic A"), ("p-b", "Synthetic B")] {
                            let person = RealmManualDialoguePerson()
                            person.id = id; person.name = name; person.novelID = novelID
                            realm.add(person, update: .modified)
                        }
                    }
                    if !prefix.isEmpty {
                        let person = RealmManualDialoguePerson()
                        person.id = "position-check"
                        person.novelID = novelID
                        person.name = "Position Check"
                        realm.add(person, update: .modified)
                    }
                    RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "検証ページ", content: scrollText + "😀地の文。「最初のセリフです」 前後の文脈。『二つ目のセリフです』\n「外側『内側』終わり」", novelID: novelID, chapterNumber: 1, downloadDate: Date()))
                    RealmStoryBulk.SetStoryWith(realm: realm, story: Story(url: "", subtitle: "次のページ", content: (mergeFixture ? "次郎太が登場。" : "")+"別のページ。\n「ページを切り替えました」", novelID: novelID, chapterNumber: 2, downloadDate: Date()))
                    if mergeFixture {RealmStoryBulk.SetStoryWith(realm:realm,story:Story(url:"",subtitle:"第三ページ",content:"太次郎が登場。\n「三番目のページ」",novelID:novelID,chapterNumber:3,downloadDate:Date()))}
                    if ProcessInfo.processInfo.arguments.contains("-ManualDialoguePeopleEditing") {
                        for (id,name,gender) in [("male","男性声検証","masculine"),("female","女性声検証","feminine"),("neutral","中性声検証","neutral"),("unset","未設定声検証","")] {
                            let person=RealmManualDialoguePerson();person.id="people-fixture-"+id;person.name=name;person.novelID=novelID
                            if id != "unset" {
                                let voice=RealmSpeakerSetting();voice.name="fixture-people-voice-"+id;voice.type="AVSpeechSynthesizer"
                                voice.aiGenderImpression=gender;voice.aiVoiceBinding=SpeakerAIProfile.binding(voice)
                                realm.add(voice,update:.modified);person.speakerID=voice.name
                            }
                            realm.add(person,update:.modified)
                        }
                        for (chapter,content,ids) in [(1,scrollText+"😀地の文。「最初のセリフです」 前後の文脈。『二つ目のセリフです』\n「外側『内側』終わり」",["male","female","neutral"]),(2,"別のページ。\n「ページを切り替えました」",["male"])] {
                            for (quote,id) in zip(ManualDialogueDetector.candidates(content),ids) {
                                let a=RealmManualDialogueAssignment();a.novelID=novelID;a.chapterNumber=chapter;a.contentHash=ManualDialogueDetector.hash(content)
                                a.location=quote.range.location;a.length=quote.range.length;a.kind="person";a.personID="people-fixture-"+id
                                realm.add(a,update:.modified)
                            }
                        }
                    }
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
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueAICompletion") {
            try? AIDialogueReviewStore().discard(novelID, 1)
        }
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueIntegratedAI") {
            let store = AIDialogueReviewStore()
            try? store.discard(novelID,1)
            let managementFixture=ProcessInfo.processInfo.arguments.contains("-ManualDialogueImageManagementFixture")
            let sharedImageID=UUID(uuidString:"00000000-0000-4000-8000-000000000001")!
            if managementFixture {
                let images=ManualDialogueUserImageStore.shared
                if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset") {try? FileManager.default.removeItem(at:images.directory)}
                for (suffix,color) in [(1,UIColor.red),(2,UIColor.blue),(3,UIColor.green)] {
                    let id=UUID(uuidString:String(format:"00000000-0000-4000-8000-%012d",suffix))!
                    if images.image(id) == nil {
                        let format=UIGraphicsImageRendererFormat();format.scale=1
                        let image=UIGraphicsImageRenderer(size:CGSize(width:64,height:64),format:format).image{_ in
                            color.setFill();UIRectFill(CGRect(x:6,y:6,width:52,height:52))
                        }
                        if let finished=try? ManualDialogueUserImageStore.finish(image) {
                            _=images.commit(finished,id:id,savePerson:{true})
                        }
                    }
                }
            }
            RealmUtil.RealmBlock { realm in
                RealmUtil.WriteWith(realm:realm) { realm in
                    let secondName = ProcessInfo.processInfo.arguments.contains("-ManualDialogueAccessibilitySkillName") ? "スキル名読み上げ" : "別の人物"
                    let selection06 = ProcessInfo.processInfo.arguments.contains("-ManualDialogueSelection06")
                    let fullbodyColors = ProcessInfo.processInfo.arguments.contains("-ManualDialogueFullbodyColors")
                    func styleJSON(_ style: ManualDialogueAvatarStyle) -> String {
                        (try? JSONEncoder().encode(style)).map { String(decoding: $0, as: UTF8.self) } ?? ""
                    }
                    for (id,name) in [("integration-first","候補の長い人物名を表示する検証用の人物"),("integration-second-2",secondName)] {
                        let person=RealmManualDialoguePerson();person.id=id;person.name=name;person.novelID=novelID
                        if managementFixture {
                            person.avatarStyleJSON=styleJSON(.init(artwork:27,userImageID:sharedImageID))
                        } else if selection06 {
                            let lightInk = fullbodyColors && id == "integration-second-2"
                            person.avatarStyleJSON = styleJSON(.init(artwork: id == "integration-first" ? 61 : 65,
                                background: lightInk ? 0x23334D : 0xDBEAF2, ink: lightInk ? 0xF4D59E : 0x183A58,
                                face: id == "integration-first" ? 0xF1C9A0 : 0x664538, border: 0x446688))
                        }
                        realm.add(person,update:.modified)
                    }
                }
                if let snapshot=try? AIAnalysisRealmStore.snapshot(realm:realm,novelID:novelID,chapter:1) {
                    let quotes=snapshot.quotes.map {AIQuoteProposal(id:$0.id,personID:"integration-first")}
                    var saved=AISavedDialogueReview(snapshot:snapshot,mode:.dialogue,result:.init(quotes:quotes),draft:.init(),connectionID:"synthetic",identityHash:"synthetic")
                    if ProcessInfo.processInfo.arguments.contains("-ManualDialogueIntegratedRawConflict"), let first = quotes.first {
                        saved.result.quotes[0] = .init(id: first.id, personID: nil)
                        saved.result.withheldQuotes = [first.id: "quote-id"]
                    } else if let first=quotes.first {saved.alternatives=[first.id:"integration-second-2"]}
                    try? store.save(saved)
                }
            }
        }
        if #available(iOS 16,*),ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingPeople"),ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingReset") {
            RealmUtil.RealmBlock {realm in
                if let snapshot=try? AIAnalysisRealmStore.snapshot(realm:realm,novelID:novelID,chapter:1) {
                    let result=AIAnalysisResult(people:[.init(id:"fixture-person",name:"地の文",evidence:"😀地の文")])
                    try! AIDialogueReviewStore().save(.init(snapshot:snapshot,mode:.people,mergeTargets:[:],result:result,draft:.init(),connectionID:"synthetic-no-auth",identityHash:"synthetic"))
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
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingMainTabs") {
            RealmUtil.RealmBlock { realm in
                if let global=RealmGlobalState.GetInstanceWith(realm:realm) {
                    RealmUtil.WriteWith(realm:realm) { _ in global.isOpenRecentNovelInStartTime=false }
                }
            }
            if ProcessInfo.processInfo.arguments.contains("-TabNavigationTestingImport") {
                let url="https://example.invalid/navigation/1"
                RealmUtil.RealmBlock {realm in
                    RealmUtil.WriteWith(realm:realm) {realm in
                        let novel=RealmNovel();novel.novelID=url;novel.url=url;novel.title="Navigation Test Novel";novel.type = .URL;novel.isNotNeedUpdateCheck=true
                        novel.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:url,chapterNumber:1);novel.m_readingChapterStoryID=novel.m_lastChapterStoryID
                        realm.add(novel,update:.modified)
                        RealmStoryBulk.SetStoryWith(realm:realm,story:Story(url:url,subtitle:"Synthetic",content:"Synthetic navigation test text.",novelID:url,chapterNumber:1,downloadDate:Date()))
                    }
                }
                let site=StorySiteInfo(id:"tab-navigation-site",name:"Navigation Site",pageElementV2:"body:本文/Body=//*[@id='body']\nnotes:注記/Notes=//*[@id='notes']",url:"^https://example\\.invalid/navigation/",title:nil,subtitle:nil,firstPageLink:nil,nextLink:nil,tag:nil,author:nil,isNeedHeadless:nil,injectStyle:nil,nextButton:nil,firstPageButton:nil,waitSecondInHeadless:nil,forceClickButton:nil,resourceUrl:nil,overrideUserAgent:nil,forceErrorMessageAndElement:nil,scrollTo:nil,isNeedWhitespaceSplitForTag:nil)
                StoryHtmlDecoder.shared.lock.lock()
                StoryHtmlDecoder.shared.siteInfoArrayArray=[[site],[site],[site]]
                StoryHtmlDecoder.shared.nextExpireDate=Date().addingTimeInterval(3600)
                StoryHtmlDecoder.shared.lock.unlock()
            }
            if ProcessInfo.processInfo.arguments.contains("-TabNavigationTestingLogs") {
                try? AIResponseLogStore.shared.clear()
                AIResponseLogStore.shared.record(model:"synthetic",reason:"navigation-fixture",response:"",connectionID:nil)
            }
            NiftyUtility.UpdateCurrentVersionSaveData()
            let root=UIStoryboard(name:"Main",bundle:nil).instantiateInitialViewController()!
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueBatchFixture"),
               let tabs=root as? UITabBarController,let navigation=tabs.viewControllers?.first as? UINavigationController {
                let editor=ManualDialogueViewController(style:.insetGrouped);editor.novelID=novelID
                root.loadViewIfNeeded();navigation.viewControllers.first?.loadViewIfNeeded()
                navigation.pushViewController(editor,animated:false)
            }
            if #available(iOS 16,*),ProcessInfo.processInfo.arguments.contains("-TabNavigationTestingIrodori"),
               let tabs=root as? UITabBarController,let navigation=tabs.viewControllers?.first as? UINavigationController {
                // The simulator does not satisfy the production GPU gate. Keep the real
                // tab/root initialization and host the production screen without changing that gate.
                root.loadViewIfNeeded();navigation.viewControllers.first?.loadViewIfNeeded()
                navigation.pushViewController(UIHostingController(rootView:IrodoriSettingsView()),animated:false)
            }
            if #available(iOS 16,*),ProcessInfo.processInfo.arguments.contains("-AIFailureExactLogTesting"),
               let tabs=root as? UITabBarController,let navigation=tabs.viewControllers?.first as? UINavigationController {
                let logs=AIResponseLogStore(file:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".json"))
                let connection=UUID().uuidString
                let id=logs.record(model:"synthetic",reason:"schema",response:"",connectionID:connection,details:["marker":"EXPECTED_DIAGNOSTIC_MARKER"])
                if ProcessInfo.processInfo.arguments.contains("-AIFailureDeletedLogTesting") {try? logs.clear()}
                _ = logs.record(model:"synthetic-newer",reason:"other-request",response:"",connectionID:connection,details:["marker":"UNRELATED_DIAGNOSTIC_MARKER"])
                let failure=AIAnalysisFailure.make(AIResponseValidationError(reason:"schema",logID:ProcessInfo.processInfo.arguments.contains("-AIFailureUnsavedLogTesting") ? nil:id,recordAttempted:true),mode:.people,connectionID:connection)
                let screen=List {TabSafeNavigationLink(NSLocalizedString("IrodoriL10n_Saved_failure_logs",value:"Saved failure logs",comment:"")){AIAnalysisFailureLogView(failure:failure,store:logs)}.accessibilityIdentifier("ExactFailureLogEntry")}.navigationTitle("Synthetic AI failure")
                root.loadViewIfNeeded();navigation.viewControllers.first?.loadViewIfNeeded()
                navigation.pushViewController(UIHostingController(rootView:screen),animated:false)
            }
            return root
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
        if ProcessInfo.processInfo.arguments.contains("-ManualDialogueUITestingNavigation") {
            let reader=UIViewController();reader.title="本文"
            navigation.setViewControllers([reader,screen],animated:false)
        }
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


private final class ManualPersonMergeTargetPicker:UITableViewController,UISearchResultsUpdating {
    let rows:[(String,String)],choose:(String)->Void
    private let search=UISearchController(searchResultsController:nil)
    private var visible:[(String,String)]=[]
    init(rows:[(String,String)],choose:@escaping(String)->Void){self.rows=rows.sorted{let c=$0.1.localizedStandardCompare($1.1);return c == .orderedSame ? $0.0<$1.0:c == .orderedAscending};self.choose=choose;super.init(style:.insetGrouped)}
    required init?(coder:NSCoder){fatalError()}
    override func viewDidLoad(){super.viewDidLoad();title=NSLocalizedString("IrodoriL10n_Choose_character_to_keep", value: "Choose character to keep", comment: "Irodori and AI interface");tableView.accessibilityIdentifier="ManualPersonMergeTargets";tableView.rowHeight=UITableView.automaticDimension;tableView.estimatedRowHeight=54;search.searchResultsUpdater=self;search.obscuresBackgroundDuringPresentation=false;search.searchBar.placeholder=NSLocalizedString("IrodoriL10n_Search_character_names", value: "Search character names", comment: "Irodori and AI interface");navigationItem.searchController=search;navigationItem.hidesSearchBarWhenScrolling=false;visible=rows}
    func updateSearchResults(for searchController:UISearchController){let q=searchController.searchBar.text ?? "";visible=rows.filter{q.isEmpty || $0.1.localizedStandardContains(q)};tableView.reloadData()}
    override func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int)->Int{visible.count}
    override func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath)->UITableViewCell{let cell=UITableViewCell(style:.subtitle,reuseIdentifier:nil);cell.textLabel?.text=visible[indexPath.row].1;cell.textLabel?.numberOfLines=0;cell.accessibilityIdentifier="ManualPersonMergeTarget-"+visible[indexPath.row].0;return cell}
    override func tableView(_ tableView:UITableView,didSelectRowAt indexPath:IndexPath){choose(visible[indexPath.row].0)}
}

/// Confirmation is the only write. Cancel leaves a pending novel pending.
final class ManualDialogueRuleViewController: UITableViewController {
    private let content: String
    private let current: DialogueDetectionRule?
    private var selected: DialogueDetectionRule?
    private let saveRule: (DialogueDetectionRule) throws -> Void
    private var saveButton: UIBarButtonItem!
    init(content: String, current: DialogueDetectionRule?, save: @escaping (DialogueDetectionRule) throws -> Void) {
        self.content = content; self.current = current; selected = current; saveRule = save
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("DialogueRule_Title", value: "Dialogue detection for this novel", comment: "")
        tableView.accessibilityIdentifier = "DialogueRulePicker"
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 80
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: NSLocalizedString("Cancel_button", value: "Cancel", comment: ""), style: .plain, target: self, action: #selector(cancel))
        saveButton = UIBarButtonItem(title: NSLocalizedString("DialogueRule_Save", value: "Use selected rule", comment: ""), style: .done, target: self, action: #selector(save))
        saveButton.accessibilityIdentifier = "DialogueRuleSave"; saveButton.isEnabled = selected != nil
        navigationItem.rightBarButtonItem = saveButton
    }
    override func numberOfSections(in tableView: UITableView) -> Int { 4 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 1 ? DialogueDetectionRule.allCases.count : 1 }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch section {
        case 1: return NSLocalizedString("DialogueRule_Presets", value: "Quotation style", comment: "")
        case 2: return NSLocalizedString("DialogueRule_Source", value: "Text from the current chapter", comment: "")
        case 3: return NSLocalizedString("DialogueRule_Preview", value: "Current and selected detection", comment: "")
        default: return nil
        }
    }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0; cell.detailTextLabel?.numberOfLines = 0
        switch path.section {
        case 0:
            cell.textLabel?.text = NSLocalizedString("DialogueRule_Notice", value: "This rule is saved for this novel and does not follow the app language. Dialogue no longer detected by the new rule will be read without its saved speaker override. Saved assignments are not deleted. Returning to the original rule reactivates assignments whose chapter, text, and range still match.", comment: "")
        case 1:
            let rule = DialogueDetectionRule.allCases[path.row]
            cell.textLabel?.text = rule.title; cell.accessoryType = selected == rule ? .checkmark : .none
            cell.accessibilityIdentifier = "DialogueRule-" + rule.rawValue
        case 2:
            cell.textLabel?.text = String(content.prefix(1500))
        default:
            func preview(_ rule: DialogueDetectionRule?) -> String {
                guard let rule else { return NSLocalizedString("DialogueRule_Unselected", value: "Not selected", comment: "") }
                let candidates = ManualDialogueDetector.candidates(content, rule: rule)
                return rule.title + "\n" + String(format: NSLocalizedString("DialogueRule_Count", value: "Detected: %d", comment: ""), candidates.count) + "\n" + candidates.prefix(4).map { String($0.text.prefix(180)) }.joined(separator: "\n")
            }
            cell.textLabel?.text = NSLocalizedString("DialogueRule_Current", value: "Current rule", comment: "") + "\n" + preview(current)
            cell.detailTextLabel?.text = NSLocalizedString("DialogueRule_Selected", value: "Selected rule", comment: "") + "\n" + preview(selected)
            cell.accessibilityIdentifier = "DialogueRulePreview"
        }
        cell.selectionStyle = path.section == 1 ? .default : .none
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        guard path.section == 1 else { return }
        selected = DialogueDetectionRule.allCases[path.row]; saveButton.isEnabled = true; tableView.reloadData()
    }
    @objc private func cancel() { navigationController?.popViewController(animated: true) }
    @objc private func save() {
        guard let selected else { return }
        do { try saveRule(selected); navigationController?.popViewController(animated: true) }
        catch {
            let alert = UIAlertController(title: NSLocalizedString("DialogueRule_SaveFailed", value: "Could not save the rule", comment: ""), message: NSLocalizedString("DialogueRule_SaveHelp", value: "The novel or its settings may have changed. Return to the previous screen and try again.", comment: ""), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default)); present(alert, animated: true)
        }
    }
}
