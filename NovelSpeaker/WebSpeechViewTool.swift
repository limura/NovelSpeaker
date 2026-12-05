//
//  WebSpeechView.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2021/05/17.
//  Copyright © 2021 飯村卓司. All rights reserved.
//
// WKWebView 上に指定された文字列またはHTMLを表示しつつ、
// 読み上げ箇所更新イベントを受け取るとその読み上げ位置を表示する
//

/*
 TODO:
 - 横書きの時に読み上げ位置の自動スクロールがうまくいかない
 - 読み上げ位置の表示のための選択範囲表示がされていない場合に表示されない問題
 - 読み上げ位置がズレる問題
   - 上記の問題に関連して選択範囲から取得される読み上げ位置がズレているかもしれない
 - 読み替え辞書に登録のみにする、や、読み替え辞書に登録するが追加されていない
 
 正しいJavaScriptの注入方法ぽいのとか、JavaScript側のイベントハンドラをObjective-c側で受ける方法が書いてある
 https://stackoverflow.com/questions/50846404/how-do-i-get-the-selected-text-from-a-wkwebview-from-objective-c
 */

import UIKit
import WebKit

extension UIColor {
    var cssColor:String? {
        get {
            var red:CGFloat = 0
            var green:CGFloat = 0
            var blue:CGFloat = 0
            var alpha:CGFloat = 0
            if self.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
               , !red.isInfinite, !red.isNaN
               , !green.isInfinite, !green.isNaN
               , !blue.isInfinite, !blue.isNaN
               , !alpha.isInfinite, !alpha.isNaN
            {
                return "rgba(\(String(format: "%d", Int(red*255))), \(String(format: "%d", Int(green*255))), \(String(format: "%d", Int(blue*255))), \(alpha))"
            }
            return nil
        }
    }
}

public class CustomWKWebView: WKWebView {
    // WKWebView で長押しして出て来るメニューの項目を減らします
    // from http://qiita.com/watt1006/items/2425bfa1720d522d05fd
    //
    // iOS 16 以降は buildMenu(with:) 側でメニューのツリーを走査して選別するため、
    // canPerformAction は主に iOS 15 用の経路になる。
    // (どちらも EditMenuFilter の同じ判定を使うので結果は一致する)
    //
    // 発話位置への自動スクロール(と selection の張り替え)が一時停止している間だけ true になります。
    // 通常版(CustomUITextView)と同じ理由で、発話中の長押しメニューを通すのはこの間だけに限定します。
    public var isScrollFollowSuspended: Bool = false
    // 一時停止中にだけ表示する「ここから発話開始」の selector。
    public var speakFromHereSelector: Selector? = nil
    // canPerformAction で true を返すと action がこの WKWebView 自身に送られてしまうので、
    // 実装のある ViewController を送り先として明示しておく(通常版と同じ理由)。
    public weak var speakFromHereTarget: AnyObject? = nil

    override public func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        if let speakFromHereSelector = self.speakFromHereSelector, action == speakFromHereSelector {
            return self.speakFromHereTarget
        }
        return super.target(forAction: action, withSender: sender)
    }

    override public func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if let speakFromHereSelector = self.speakFromHereSelector, action == speakFromHereSelector {
            return StorySpeaker.shared.isPlayng && self.isScrollFollowSuspended
        }
        if StorySpeaker.shared.isPlayng {
            return false
        }
        if !EditMenuFilter.isAllowedForCanPerformAction(action: action) {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }

    // WKWebView には UITextViewDelegate.editMenuForTextIn 相当の物が無いが、
    // iOS 16 以降は長押しの編集メニューも UIMenuBuilder(.context)経由で組み立てられており、
    // レスポンダである WKWebView の buildMenu(with:) にそのツリーが渡ってくる。
    // ここで選別すれば、セレクタ名を知らない項目(OS が後から増やした物)も落とせる。
    override public func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        if #available(iOS 16.0, *) {
            // 実機で実際に出てくる項目を集めるためのダンプ(隠しデバッグ設定が有効な時だけ動く)。
            // 選別する前のツリーを記録したいので apply() より先に呼ぶ。
            if builder.system == .context, let root = builder.menu(for: .root) {
                EditMenuFilter.DumpEditMenuIfNeeded(elements: root.children, sourceName: "WKWebView", selectedText: nil)
            }
            EditMenuFilter.apply(builder: builder)
        }
    }
}

class WebSpeechViewTool: NSObject, WKNavigationDelegate {
    var wkWebView:CustomWKWebView? = nil
    private(set) var pageSearchDocumentGeneration: UInt64 = 0
    private(set) var isPageSearchReady = false
    private var contentNavigation: WKNavigation?
    var pageSearchDocumentWillChange: (() -> Void)?
    private(set) var audioColorDocument: UUID?

    static func supportsAudioColors(_ type: RealmDisplaySetting.ViewType?) -> Bool {
        guard #available(iOS 17.2, macCatalyst 17.2, *) else { return false }
        return type == .webViewHorizontal || type == .webViewVertical || type == .webViewVertical2Column
    }

    func paintAudioColors(document: UUID, marks: [WebReaderAudioColors.Mark], completion: ((Bool) -> Void)? = nil) {
        guard audioColorDocument == document, isPageSearchReady, let web = wkWebView,
              let data = try? JSONEncoder().encode(marks), let json = String(data: data, encoding: .utf8) else {
            completion?(false); return
        }
        web.evaluateJavaScript("ApplyNovelSpeakerAudioColors('\(document.uuidString)', \(json))") { value, _ in
            completion?(value as? Bool == true)
        }
    }
    struct PageSearchResult {
        let count: Int
        let position: Int
        let edge: Bool
    }
    // JSON arguments are data, never raw query source. No speech offset conversion is involved.
    func pageSearch(_ action: String, session: String, query: String = "", direction: Int = 1,
                    completion: ((PageSearchResult?) -> Void)? = nil) {
        guard ["begin", "search", "clear", "end"].contains(action), isPageSearchReady,
              let web = wkWebView,
              let data = try? JSONSerialization.data(withJSONObject: [session, query, direction]),
              let json = String(data: data, encoding: .utf8) else { completion?(nil); return }
        let generation = pageSearchDocumentGeneration
        let escaped = json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let script = "(function(a){return NovelSpeakerPageSearch.\(action)(a[0],a[1],a[2]);})(\(escaped))"
        web.evaluateJavaScript(script) { [weak self, weak web] value, error in
            guard let self, let web, self.wkWebView === web, self.pageSearchDocumentGeneration == generation,
                  error == nil, let result = value as? [String: Any],
                  let count = result["count"] as? Int, let position = result["position"] as? Int else { completion?(nil); return }
            completion?(PageSearchResult(count: count, position: position, edge: result["edge"] as? Bool ?? false))
        }
    }

    // WebView側で8ptを確保するため、生成した本文だけの標準body余白を全画面時に取り除く。
    // WebViewOriginalで読み込む外部サイトのCSSには適用しない。
    var isReaderFullscreen = false
    private static let readerFullscreenStyleID = "NovelSpeakerReaderFullscreenStyle"
    private static let readerFullscreenCSS = "body.NovelSpeakerBody { margin: 0; padding: 0; }"

    func updateReaderFullscreenStyle(completionHandler: (() -> Void)? = nil) {
        guard let webView = wkWebView else { completionHandler?(); return }
        let script = """
        (() => {
          const id = '\(Self.readerFullscreenStyleID)';
          if (\(isReaderFullscreen ? "true" : "false") && document.body?.classList.contains('NovelSpeakerBody')) {
            let style = document.getElementById(id);
            if (!style) { style = document.createElement('style'); style.id = id; document.head.appendChild(style); }
            style.textContent = '\(Self.readerFullscreenCSS)';
          } else { document.getElementById(id)?.remove(); }
          // CSS再配置を確定させてから可視位置を復元する。
          return document.body?.getBoundingClientRect().height ?? 0;
        })()
        """
        webView.evaluateJavaScript(script) { _, _ in completionHandler?() }
    }
    var loadCompletionHandler:(() -> Void)? = nil
    var siteInfoArray:[StorySiteInfo] = []
    var allowUrl:URL? = nil
    
    func removeDelegate(){
        if let webView = self.wkWebView {
            webView.navigationDelegate = nil;
        }
    }
    
    public func applyFromHtmlString(webView:CustomWKWebView, html:String, baseURL: URL?, siteInfoArray:[StorySiteInfo] = [], audioColorDocument: UUID? = nil, completionHandler:(() -> Void)?){
        self.audioColorDocument = audioColorDocument
        pageSearchDocumentGeneration &+= 1; isPageSearchReady = false
        removeDelegate()
        loadCompletionHandler = completionHandler
        self.wkWebView = webView
        self.siteInfoArray = siteInfoArray
        webView.allowsLinkPreview = false
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        contentNavigation = webView.loadHTMLString(html, baseURL: baseURL)
    }
    
    public func applyFromNovelSpeakerString(webView:CustomWKWebView, content: String, foregroundColor: UIColor, backgroundColor: UIColor, font:UIFont?, viewType:RealmDisplaySetting.ViewType?, lineSpacingDisplayValue: CGFloat?, baseURL: URL?, siteInfoArray:[StorySiteInfo] = [], completionHandler:(() -> Void)?){
        let document = Self.supportsAudioColors(viewType) ? UUID() : nil
        let html = createContentHTML(content: content, foregroundColor: foregroundColor, backgroundColor: backgroundColor,
                                     font: font, viewType: viewType, lineSpacingDisplayValue: lineSpacingDisplayValue, audioColorDocument: document)
        applyFromHtmlString(webView: webView, html: html, baseURL: baseURL, audioColorDocument: document, completionHandler: completionHandler)
    }
    
    public func loadUrl(webView:CustomWKWebView, request:URLRequest, siteInfoArray:[StorySiteInfo] = [], completionHandler:(() -> Void)?){
        pageSearchDocumentGeneration &+= 1; isPageSearchReady = false
        removeDelegate()
        loadCompletionHandler = completionHandler
        self.wkWebView = webView
        self.siteInfoArray = siteInfoArray
        audioColorDocument = nil
        self.allowUrl = request.url
        webView.navigationDelegate = self
        contentNavigation = webView.load(request)
    }
    
    func loadInjectScript() -> String? {
        guard let path = Bundle.main.path(forResource: "WebSpeechViewTool_Inject", ofType: "js") else { return nil }
        return try? String.init(contentsOfFile: path)
    }
    
    // WKWebView の読み込み開始ハンドラ
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let allowUrl = self.allowUrl, let targetUrl = navigationAction.request.url, allowUrl == targetUrl {
            return .allow
        }
        if let targetUrl = navigationAction.request.url, targetUrl.absoluteString == "about:blank" {
            return .allow
        }
        return .cancel
    }
    
    // Same-URL site reloads are also new documents, not only app-initiated chapter loads.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === wkWebView, navigation !== contentNavigation else { return }
        contentNavigation = navigation
        audioColorDocument = nil
        pageSearchDocumentGeneration &+= 1; isPageSearchReady = false
        pageSearchDocumentWillChange?()
    }

    // WKWebView の読み込み完了ハンドラ
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === contentNavigation else { return }
        if webView.canBecomeFirstResponder {
            print("can become first responder")
            webView.becomeFirstResponder()
            webView.window?.makeKeyAndVisible()
        }else{
            print("can NOT become first responder")
        }
        let siteInfoJSONString:String
        if self.siteInfoArray.count > 0 {
            siteInfoJSONString = "[\(self.siteInfoArray.map({$0.generatePageElementOnlySiteInfoString()}).joined(separator: ","))]"
        }else{
            siteInfoJSONString = ""
        }
        let jsFunctions = loadInjectScript() ?? "";
        let jsString = jsFunctions.replacingOccurrences(of: "var elementArray = CreateElementArray();", with: "var elementArray = CreateElementArray(\(siteInfoJSONString));")
        // JavaScript関数群を色々注入しておく
        let generation = pageSearchDocumentGeneration
        evaluateJsToString(jsString: jsString) { [weak self] result in
            guard let self, self.pageSearchDocumentGeneration == generation else { return }
            self.isPageSearchReady = result != nil
            if let completionHandler = self.loadCompletionHandler {
                completionHandler()
            }
        }
    }
    
    // JSの結果はcompletionで受け取る。メインRunLoopを回す同期待ちは
    // ロード中のNavigation policyや画面遷移の進行を妨げるため行わない。
    func evaluateJsToString(jsString:String, completionHandler:((String?) -> Void)?){
        if !Thread.isMainThread {
            DispatchQueue.main.async { [self] in evaluateJsToString(jsString: jsString, completionHandler: completionHandler) }
            return
        }
        guard let wkWebView = self.wkWebView else {
            return
        }
        wkWebView.evaluateJavaScript(jsString) { (node, err) in
            var result:String? = nil;
            defer {
                if let completionHandler = completionHandler {
                    completionHandler(result)
                }
            }
            if let err = err {
                print("js err:", err.localizedDescription, "code:", jsString)
                //print("js err stacktrace:\n\(Thread.callStackSymbols.joined(separator: "\n"))")
                return
            }
            guard let nodeString = node as? String else {
                print("js node == nil")
                print(jsString)
                return
            }
            result = nodeString
        }
    }
    func evaluateJsToDouble(jsString:String, completionHandler:((Double?) -> Void)?){
        if !Thread.isMainThread {
            DispatchQueue.main.async { [self] in evaluateJsToDouble(jsString: jsString, completionHandler: completionHandler) }
            return
        }
        guard let wkWebView = self.wkWebView else {
            return
        }
        wkWebView.evaluateJavaScript(jsString) { (node, err) in
            var result:Double? = nil;
            defer {
                if let completionHandler = completionHandler {
                    completionHandler(result)
                }
            }
            if let err = err {
                print("js err:", err.localizedDescription)
                print(jsString)
                return
            }
            guard let resultDouble = node as? Double else {
                print("js node == nil")
                print(jsString)
                return
            }
            result = resultDouble
        }
    }
    func evaluateJsToStringDoubleDictionary(jsString:String, completionHandler:(([String:Double]?) -> Void)?){
        if !Thread.isMainThread {
            DispatchQueue.main.async { [self] in evaluateJsToStringDoubleDictionary(jsString: jsString, completionHandler: completionHandler) }
            return
        }
        guard let wkWebView = self.wkWebView else {
            return
        }
        wkWebView.evaluateJavaScript(jsString) { (node, err) in
            var result:[String:Double]? = nil;
            defer {
                completionHandler?(result)
            }
            if let err = err {
                print("js err:", err.localizedDescription)
                print(jsString)
                return
            }
            guard let resultDouble = node as? [String:Double] else {
                print("js node == nil")
                print(jsString)
                return
            }
            result = resultDouble
        }
    }

    
    func assignCSS(cssString:String){
        let oneLineCssString = cssString.replacingOccurrences(of: "\n|\r\n", with: "", options: .regularExpression, range: nil)
        let js = "var styleNode = document.createElement('style');styleNode.innerHTML = \"\(oneLineCssString)\";document.head.appendChild(styleNode); 'OK';"
        evaluateJsToString(jsString: js, completionHandler: nil)
    }
    
    func injectJS(jsString:String) {
        evaluateJsToString(jsString: jsString, completionHandler: nil)
    }
    
    func getSpeechText(completionHandler:((String?) -> Void)?) {
        evaluateJsToString(jsString: "GenerateWholeText(elementArray,0);", completionHandler: completionHandler)
    }
    func highlightSpeechLocation(location:Int, length:Int, preserveSelection: Bool = false, completionHandler:(()->Void)? = nil) {
        evaluateJsToString(jsString: "HighlightFromIndex(\(location), \(length), \(preserveSelection)); \"OK\";", completionHandler: { _ in completionHandler?() })
    }
    func scrollToIndex(location:Int, length:Int, scrollRatio:Double, followingSpeech: Bool = false, completionHandler:(()->Void)? = nil){
        evaluateJsToString(jsString: "ScrollToIndex(\(location), \(scrollRatio), \(followingSpeech)); \"OK\";", completionHandler: { _ in completionHandler?() })
    }
    struct VisibleReaderAnchor {
        let index: Int
        let xRatio: Double
        let yRatio: Double
        let vertical: Bool
        let snapsBySection: Bool
    }

    func getReaderVisibleAnchor(reuseSectionAnchor: Bool = false, completionHandler: @escaping (VisibleReaderAnchor?) -> Void) {
        evaluateJsToStringDoubleDictionary(jsString: "GetReaderVisibleAnchor(\(reuseSectionAnchor));") { result in
            guard let result, let index = result["index"], let x = result["xRatio"], let y = result["yRatio"], let vertical = result["vertical"] else {
                completionHandler(nil); return
            }
            completionHandler(VisibleReaderAnchor(index: Int(index), xRatio: x, yRatio: y, vertical: vertical != 0, snapsBySection: result["sectionSnap"] == 1))
        }
    }

    // 正常な本文を読み直すと、復帰直後のWKWebView自身の位置復元と競合する。
    func checkGeneratedReaderOnResume(keep: @escaping (VisibleReaderAnchor) -> Void, recover: @escaping () -> Void) {
        guard let web = wkWebView, !web.isLoading else { return }
        getReaderVisibleAnchor(reuseSectionAnchor: true) { [weak self, weak web] anchor in
            guard let self, let web, self.wkWebView === web, !web.isLoading else { return }
            if let anchor { keep(anchor) }
            else { recover() }
        }
    }

    func restoreReaderVisibleAnchor(_ anchor: VisibleReaderAnchor, retainSectionAnchor: Bool = false, completionHandler: (() -> Void)? = nil) {
        if anchor.snapsBySection {
            evaluateJsToString(jsString: "NovelSpeakerSectionSnap.restoreLeading(\(anchor.index), \(retainSectionAnchor)); \"OK\";") { _ in completionHandler?() }
            return
        }
        if anchor.vertical, let web = wkWebView {
            Task { @MainActor in
                _ = try? await web.callAsyncJavaScript(
                    "await NovelSpeakerVerticalPosition.restore(index, xRatio, retain);",
                    arguments: ["index": anchor.index, "xRatio": anchor.xRatio, "retain": retainSectionAnchor],
                    in: nil, contentWorld: .page
                )
                completionHandler?()
            }
            return
        }
        // DOMの再配置後の矩形差分をnative scrollViewへ適用する。CSS smooth scrollや
        // 保存済み発話位置を変更せず、横書きの縦方向だけを調整する。
        evaluateJsToStringDoubleDictionary(jsString: "GetReaderAnchorRect(\(anchor.index));") { [weak self] result in
            guard let web = self?.wkWebView, let result, let y = result["y"] else { completionHandler?(); return }
            let scroll = web.scrollView
            var offset = scroll.contentOffset
            offset.y += CGFloat(y - anchor.yRatio * Double(web.bounds.height))
            offset.y = min(max(0, offset.y), max(0, scroll.contentSize.height - scroll.bounds.height))
            scroll.setContentOffset(offset, animated: false)
            completionHandler?()
        }
    }

    // 自動スクロールの一時停止中は、ハイライトは動かすが selection の張り替えはしないようにする。
    func setKeepUserSelection(_ value:Bool) {
        evaluateJsToString(jsString: "SetKeepUserSelection(\(value ? "true" : "false"));", completionHandler: { _ in })
    }
    func getSelectedLocation(completionHandler:((Int?)->Void)?){
        evaluateJsToDouble(jsString: "GetSelectedIndex();") { (result) in
            if let result = result, result.isNaN == false, result.isInfinite == false {
                completionHandler?(Int(result))
            }else{
                completionHandler?(nil)
            }
        }
    }
    func getSelectedString(completionHandler:((String?)->Void)?){
        evaluateJsToString(jsString: "GetSelectedString();") { result in
            completionHandler?(result)
        }
    }
    func getSelectedRange(completionHandler:@escaping ((Int?,Int?)->Void)){
        evaluateJsToStringDoubleDictionary(jsString: "GetSelectedRange();") { result in
            guard let result = result, let startIndex = result["startIndex"], let endIndex = result["endIndex"] else {
                completionHandler(nil, nil)
                return
            }
            completionHandler(NiftyUtility.DoubleToInt(value: startIndex), NiftyUtility.DoubleToInt(value: endIndex))
        }
    }
    func getCurrentDisplayLocation(xRatio:Double, yRatio:Double, completionHandler:@escaping ((Int?)->Void)) {
        evaluateJsToDouble(jsString: "GetCurrentDisplayLocation(\(xRatio), \(yRatio))") { location in
            guard let location = location, !location.isInfinite, !location.isNaN else { completionHandler(nil); return }
            completionHandler(Int(location))
        }
    }
    
    func hideNotPageElement(completionHandler: (()->Void)?){
        evaluateJsToString(jsString: "HideOtherElements(document.body, elementArray);\"OK\";", completionHandler: { _ in
            completionHandler?()
        })
    }
    
    func convertNovelSepakerStringToHTML(text:String) -> String {
        return text.replacingOccurrences(of: "\\|([^|(]+?)[(]([^)]+?)[)]", with: "<ruby> $1<rt> $2 </rt></ruby>", options: .regularExpression, range: text.range(of: text)).replacingOccurrences(of: "\r\n", with: "  <br>").replacingOccurrences(of: "\n", with: " <br>")
    }
    
    // Source offsets are UTF-16, like the speech classifier. Invisible ruby syntax and
    // line breaks are not mapped; synthetic padding keeps the existing WebView spacing.
    static func mappedReaderHTML(_ content: String) -> String {
        let source = content as NSString
        let ruby = try! NSRegularExpression(pattern: #"\|([^|(]+?)[(]([^)]+?)[)]"#)
        let newlines = try! NSRegularExpression(pattern: #"\r?\n|\r"#)
        var html = ""
        func appendText(_ range: NSRange, prefix: String = "", suffix: String = "") {
            var cursor = range.location
            var leading = prefix
            func run(until end: Int, tail: String) {
                let length = end - cursor
                if length == 0 { html += leading + tail; return }
                let value = source.substring(with: NSRange(location: cursor, length: length))
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                html += "<span data-ns-source='\(cursor):\(length):\(leading.utf16.count)'>\(leading)\(value)\(tail)</span>"
            }
            for match in newlines.matches(in: content, range: range) {
                run(until: match.range.location, tail: match.range.length == 2 ? "  " : " ")
                html += "<br>"
                cursor = NSMaxRange(match.range)
                leading = ""
            }
            run(until: NSMaxRange(range), tail: suffix)
        }
        var offset = 0
        for match in ruby.matches(in: content, range: NSRange(location: 0, length: source.length)) {
            appendText(NSRange(location: offset, length: match.range.location - offset))
            html += "<ruby>"
            appendText(match.range(at: 1), prefix: " ")
            html += "<rt>"
            appendText(match.range(at: 2), prefix: " ", suffix: " ")
            html += "</rt></ruby>"
            offset = NSMaxRange(match.range)
        }
        appendText(NSRange(location: offset, length: source.length - offset))
        return html
    }

    func createContentHTML(content:String, foregroundColor:UIColor, backgroundColor:UIColor, font:UIFont?, viewType:RealmDisplaySetting.ViewType?, lineSpacingDisplayValue: CGFloat?, audioColorDocument: UUID? = nil) -> String {
        var fontSetting:String = "font: -apple-system-title1;"
        var fontSize:String = "18px"
        let letterSpacing:String = "0.03em"
        var lineHeight:String = "1.5em"
        var verticalModeCSS:String = ""
        var columnExCSS = ""
        let sectionSnap = viewType == .webViewVertical2Column
        var minWidthHeightCSS = ""
        let foregroundColorCSS:String
        if let fgColor = foregroundColor.cssColor {
            foregroundColorCSS = "color: \(fgColor)"
        }else{
            foregroundColorCSS = ""
        }
        let backgroundColorCSS:String
        if let bgColor = backgroundColor.cssColor {
            backgroundColorCSS = "background-color: \(bgColor)"
        }else{
            backgroundColorCSS = ""
        }

        if let displayFont = font, let viewType = viewType, let lineSpacingDisplayValue = lineSpacingDisplayValue {
            let fontWeight = displayFont.fontDescriptor.symbolicTraits.contains(.traitBold) ? "bold" : "normal"
            let fontStyle = displayFont.fontDescriptor.symbolicTraits.contains(.traitItalic) ? "italic" : "normal"
            fontSetting = "font-family: '\(displayFont.familyName)'; font-weight: \(fontWeight); font-style: \(fontStyle);"
            // font-size を UIFont の size と合わせるには、
            // 1. UIFont の .pointSize を使う
            // 2. html 側に <meta name='viewport' content='width=device-width, initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no'> を設定して端末毎のリサイズをやめさせる
            // と良いらしい
            // from: https://developer.apple.com/forums/thread/128293
            let localPixelMagnification:CGFloat = 1 //UIScreen.main.scale
            fontSize = "\(displayFont.pointSize * localPixelMagnification)px"
            let lineSpacePix = (displayFont.lineHeight + lineSpacingDisplayValue) * localPixelMagnification
            lineHeight = "\(lineSpacePix)px"
            if viewType == .webViewVertical {
                // text-combine-upright の digit は WkWebView では未実装らしいけども。(´・ω・`)
                verticalModeCSS = "writing-mode: vertical-rl; text-combine-upright: digit 2;"
            }else if viewType == .webViewVertical2Column {
                verticalModeCSS = "writing-mode: vertical-rl; text-combine-upright: digit 2;"
                columnExCSS = """
                    column-count: 2;
                    column-fill: auto;
                    column-rule: solid 1px #888888;
                    column-gap: 2.5rem;
                    width: 100vw;
                    height: 100vh;
                    height: 100dvh;
                    margin: 0;
                    """
            }
            switch viewType {
            case .normal, .webViewOriginal:
                break
            case .webViewHorizontal, .webViewVertical2Column:
                // 縦については min-height が 100% を超えていなくてもスクロールできる(バウンスできる)ようなので特に指定はしません。
                //minWidthHeightCSS = "min-height: 100.1%"
                break
            case .webViewVertical:
                // 横については min-width を 100% より大きくしておかないと、コンテンツ量が少なすぎると左右のスクロールができなくなり、バウンスがされずに前後の章への移動ができなくなるため、これを指定する必要があります。
                minWidthHeightCSS = "min-width: 100%"
                break
            }
            //print("\(fontSetting), font-size: \(fontSize), lineSpacePix: \(lineSpacePix), pointSize: \(displayFont.pointSize), font.xHeight: \(displaySetting.font.xHeight), CSS line-height: \(lineHeight), UIFont.lineHeight: \(displayFont.lineHeight), lineSpacingDisplayValue: \(displaySetting.lineSpacingDisplayValue), ascender: \(displayFont.ascender), descender: \(displayFont.descender), capHeight: \(displayFont.capHeight), leading: \(displayFont.leading) vertical: \"\(verticalModeCSS)\", UIScreen.main.scale: \(UIScreen.main.scale), UIScreen.main.nativeScale: \(UIScreen.main.nativeScale), nativeBounds.size.width: \(UIScreen.main.nativeBounds.size.width), bounds.size.width: \(UIScreen.main.bounds.size.width), ")
        }
        
        // In vertical WKWebView, proportional kana can paint glyphs at different positions
        // from the Range rectangles used by selection, search and the speech marker.
        let kanaFeatures = viewType == .webViewVertical || viewType == .webViewVertical2Column
            ? "" : "font-feature-settings: 'pkna';"
        let htmledText = audioColorDocument == nil ? convertNovelSepakerStringToHTML(text: content) : Self.mappedReaderHTML(content)
        let audioColorAttribute = audioColorDocument.map { " data-ns-audio-document='\($0.uuidString)'" } ?? ""
        /* goole font を読み込む場合はこうするよのメモ
         <html>
         <head>
         <style type="text/css">
         @import url('https://fonts.googleapis.com/css2?family=Hachi+Maru+Pop&display=swap');
         html {
           font-family: 'Hachi Maru Pop', cursive;
           font-size: \(fontPixelSize);
           letter-spacing: \(letterSpacing);
           line-height: \(lineHeight);
           font-feature-settings: 'pkna';
           \(verticalModeCSS)
         }
         */
        let sectionSnapCSS = sectionSnap ? """
html { overflow-x: hidden; }
html.NovelSpeakerSectionSnapReady { scroll-snap-type: y mandatory; }
.novelSpeakerSnapPoint {
  position: absolute; right: 0; width: 1px; height: 1px;
  pointer-events: none; scroll-snap-align: start; scroll-snap-stop: always;
}
@media (orientation: landscape) {
  body.NovelSpeakerBody { column-count: 1; column-gap: 0; column-rule: none; }
}
""" : ""
        let html = """
\(sectionSnap ? "<!doctype html>" : "")
<html>
<head>
<meta name='viewport' content='width=device-width, initial-scale=1.0, maximum-scale=1.0, minimum-scale=1.0, user-scalable=no'>
<style type="text/css">
html {
  -webkit-text-size-adjust: 100%;
  text-size-adjust: 100%;
  \(fontSetting)
  font-size: \(fontSize);
  letter-spacing: \(letterSpacing);
  line-height: \(lineHeight);
  overflow-wrap:break-word;
  \(kanaFeatures)
  \(verticalModeCSS)
}
ruby rt {
    font-size: 0.65em;
}
body.NovelSpeakerBody {
  \(foregroundColorCSS);
  \(backgroundColorCSS);
  \(columnExCSS);
  \(minWidthHeightCSS);
}
\(sectionSnapCSS)
* {
  scroll-behavior: smooth;
}
</style>
\(isReaderFullscreen ? "<style id='\(Self.readerFullscreenStyleID)'>\(Self.readerFullscreenCSS)</style>" : "")
</head>
<body class="NovelSpeakerBody"\(audioColorAttribute)\(sectionSnap ? " data-ns-section-snap" : "")>
"""
        + htmledText
        + """
</body></html>
"""
        return html
    }
    

}
