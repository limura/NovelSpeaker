//
//  WebSpeechViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2021/05/17.
//  Copyright © 2021 IIMURA Takuji. All rights reserved.
//

import UIKit
import WebKit
import RealmSwift
import IceCream
import Eureka

/*
 TODO:
 - 別ページに移動するための手段が目次等しかない
   - 末尾で引っ張って次のページに移動できたら良いね
 - 読む部分を全画面表示にする
   - 表示に関する設定項目をまとめた物がダイアログ的に表示できると良いかもしれん
 - ダークモード・ライトモードの切り替えに追従できてないかも？(traitCollectionDidChange 辺りを確認しよう)
 */

enum WebReaderFullscreenViewport {
    static let edgeMargin: CGFloat = 8

    static func insets(bounds: CGRect, occlusions: [CGRect]?, safeArea: UIEdgeInsets) -> UIEdgeInsets {
        let margin = edgeMargin
        let original = UIEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        let safe = UIEdgeInsets(top: max(margin, safeArea.top), left: max(margin, safeArea.left),
                                bottom: max(margin, safeArea.bottom), right: max(margin, safeArea.right))
        let base = bounds.inset(by: original)
        guard bounds.width > 2 * margin, bounds.height > 2 * margin else { return original }
        guard let occlusions else { return safe }

        // 矩形全体が隅の1/4 × 1/4に収まる場合だけ、本文の重なりを許す。
        // カメラの円に加えてシステムが返す周辺の領域も、個別の矩形として判定する。
        let cornerWidth = bounds.width / 4
        let cornerHeight = bounds.height / 4
        let blockers = occlusions.compactMap { region -> CGRect? in
            let visible = bounds.intersection(region)
            guard !visible.isNull, !visible.isEmpty else { return nil }
            let nearSide = visible.maxX <= bounds.minX + cornerWidth || visible.minX >= bounds.maxX - cornerWidth
            let nearEnd = visible.maxY <= bounds.minY + cornerHeight || visible.minY >= bounds.maxY - cornerHeight
            guard !(nearSide && nearEnd) else { return nil }
            let clipped = base.intersection(visible)
            return clipped.isNull || clipped.isEmpty ? nil : clipped
        }
        guard !blockers.isEmpty else { return original }

        // 矩形の端を候補とし、横幅ごとに遮蔽のない縦方向の区間を探す。
        // 複数の遮蔽があっても、読む領域は分割せず最も面積の広い矩形を使う。
        let xs = Set([base.minX, base.maxX] + blockers.flatMap { [$0.minX, $0.maxX] }).sorted()
        let sortedBlockers = blockers.sorted { $0.minY < $1.minY }
        var best: CGRect?
        var bestArea: CGFloat = 0
        func consider(_ left: CGFloat, _ right: CGFloat, _ top: CGFloat, _ bottom: CGFloat) {
            let area = (right - left) * (bottom - top)
            if bottom > top, area > bestArea {
                best = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                bestArea = area
            }
        }
        for i in xs.indices.dropLast() {
            let left = xs[i]
            for right in xs.dropFirst(i + 1) {
                var top = base.minY
                for region in sortedBlockers where region.minX < right && region.maxX > left {
                    consider(left, right, top, region.minY)
                    top = max(top, region.maxY)
                }
                consider(left, right, top, base.maxY)
            }
        }
        guard let best else { return safe }
        return UIEdgeInsets(top: best.minY - bounds.minY, left: best.minX - bounds.minX,
                            bottom: bounds.maxY - best.maxY, right: bounds.maxX - best.maxX)
    }
}

class WebSpeechViewController: UIViewController, StorySpeakerDeletgate, RealmObserverResetDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
    private let manualDialogueNavigationState = ManualDialogueEditorNavigationState()
    @objc func openManualDialogue() {
        // targetStoryID is the initial request; the shared speaker tracks the currently displayed page.
        let id = StorySpeaker.shared.storyID
        guard !id.isEmpty else { return }
        isNeedResumeSpeech = false
        ManualDialogueViewController.openFromReader(self, storyID: id, state: manualDialogueNavigationState)
    }
    var targetStoryID:String? = nil
    var isNeedResumeSpeech:Bool = false
    var isNeedUpdateReadDate:Bool = true
    var textWebView:CustomWKWebView? = nil
    let webSpeechTool = WebSpeechViewTool()
    private lazy var audioColors = WebReaderAudioColors(tool: webSpeechTool)
    private var offersAudioColors: Bool {
        StorefrontFeaturePolicy.allowsOptionalFeatures && WebSpeechViewTool.supportsAudioColors(currentViewTypeCache)
    }
    // 「全て選択」後に標準の編集メニュー(コピー等)を出すための UIEditMenuInteraction(iOS16+)。
    // availability で型を書けないので AnyObject で保持しておく。
    private var selectionEditMenuInteraction: AnyObject? = nil
    var toggleInterfaceButton:UIButton? = nil
    
    var isNeedCollectDisplayLocation = false
    var webViewDisplayWholeText:String? = nil
    var speakerDisplayWholeText:String? = nil

    var globalStateObserverToken:NotificationToken? = nil
    var displaySettingObserverToken:NotificationToken? = nil
    var novelObserverToken:NotificationToken? = nil
    var novelObserverNovelID:String = ""
    var readingChapterStoryUpdateDate:Date = Date()
    var storyObserverToken:NotificationToken? = nil
    var storyObserverBulkStoryID:String = ""

    var currentReadStoryIDChangeAlertFloatingButton:FloatingButton? = nil

    var scrollPullAndFireHandler:ScrollPullAndFireHandler? = nil

    // MARK: 発話位置への自動スクロールの一時停止(通常版 SpeechViewController と同じ考え方)
    // WebView版はハイライト(canvas)と selection が別物なので、
    // 一時停止中も「ハイライトは動かす、スクロールと selection の張り替えはしない」にする。
    var isScrollFollowSuspended:Bool = false {
        didSet {
            self.textWebView?.isScrollFollowSuspended = self.isScrollFollowSuspended
            self.webSpeechTool.setKeepUserSelection(self.isScrollFollowSuspended)
        }
    }
    var scrollFollowSuspendTimer:Timer? = nil
    var scrollFollowPendingLocation:Int? = nil
    var speakFromHereLongPressRecognizer:UILongPressGestureRecognizer? = nil

    // 画面下部のボタン群(右上のボタン群とは独立した設定。既定では何も表示しない)
    // 全画面では背景を端まで表示し、本文だけ遮蔽領域を避ける。
    private var normalWebConstraints: [NSLayoutConstraint] = []
    private var fullscreenWebConstraints: [NSLayoutConstraint] = []
    private var lastFullscreenViewportBounds: CGRect?
    private var normalScrollAdjustment: UIScrollView.ContentInsetAdjustmentBehavior?
    private var normalScrollInsets: UIEdgeInsets?
    private var normalTabBarHidden: Bool?
    private(set) var isReaderInterfaceHidden = false
    private var isTogglingReaderInterface = false
    var bottomButtonBar:SpeechViewBottomButtonBar? = nil {
        didSet { bottomButtonBar?.isHidden = isReaderInterfaceHidden }
    }
    var voicevoxCacheGenerationButtonItem: UIButton? = nil
    var bottomVoicevoxCacheGenerationButtonItem: UIButton? = nil
    var bottomStartStopButton:UIButton? = nil
    var bottomSkipBackwardButton:UIButton? = nil
    var bottomSkipForwardButton:UIButton? = nil
    // 直前に画面下部のボタン群を作った時の状態。
    // viewDidLayoutSubviews から呼ばれる事があるので、毎回作り直すと
    // 「作り直す→レイアウトが走る→また呼ばれる」で無限に回ってしまう。同じ内容なら何もしない。
    var currentBottomButtonSignature:String? = nil
    
    let previousChapterButton = UIButton()
    let nextChapterButton = UIButton()
    let chapterSlider = UISlider()
    let chapterPositionLabel = UILabel()
    var chapterPositionLabelWidthConstraint:NSLayoutConstraint? = nil
    
    var previousChapterBottomConstraint:NSLayoutConstraint? = nil
    var previousChapterTopConstraint:NSLayoutConstraint? = nil
    
    var lastChapterNumber:Int = -1
    
    var currentViewTypeCache:RealmDisplaySetting.ViewType? = nil

    @objc static weak var instance:WebSpeechViewController? = nil
    
    var searchView:SearchFloatingView? = nil
    var searchTextCache = ""
    var pageSearchSession: String?
    var pageSearchBegan = false
    var pageSearchSerial: UInt64 = 0


    let myScriptNamespace = "NovelSpeaker_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
    
    private let upperButtonBar = NovelSpeakerUtility.UpperButtonBarLayout.ReaderBar()
    var isUpperRightButtonsChanged: Bool {
        get { upperButtonBar.needsUpdate }
        set { upperButtonBar.needsUpdate = newValue }
    }

    var currentUpperButtonBarLayoutSignature: String? {
        get { upperButtonBar.signature }
        set { upperButtonBar.signature = newValue }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        // 全画面と、回転で段数が変わる縦書き2段は可視文字を保存する。
        let storyID = StorySpeaker.shared.storyID
        var readerAnchor: WebSpeechViewTool.VisibleReaderAnchor?
        let restoresAnchor = isReaderInterfaceHidden || currentViewTypeCache == .webViewVertical2Column
        if restoresAnchor {
            webSpeechTool.getReaderVisibleAnchor { readerAnchor = $0 }
        }
        super.viewWillTransition(to: size, with: coordinator)

        self.isUpperRightButtonsChanged = true
        coordinator.animate(alongsideTransition: nil) { _ in
            self.forceUpdateUpperButtons()
            if restoresAnchor, StorySpeaker.shared.storyID == storyID, let anchor = readerAnchor {
                self.view.layoutIfNeeded()
                self.webSpeechTool.restoreReaderVisibleAnchor(anchor)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let webView = WebSpeechViewController.createWkWebViewWithUserContentController(handler:self, myScriptNamespace:myScriptNamespace)
        self.textWebView = webView
        webSpeechTool.pageSearchDocumentWillChange = { [weak self] in self?.clearSearchView() }
        createUIComponents(webView: webView)
        RestartObservers()
        RealmUtil.RealmBlock { realm in
            self.loadFirstContentWith(realm: realm, storyID: targetStoryID, webView: webView)
        }
        setCustomUIMenu()
        WebSpeechViewController.instance = self
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        registNotificationCenter()
    }
    
    deinit {
        self.scrollFollowSuspendTimer?.invalidate()
        self.scrollFollowSuspendTimer = nil
        StopObservers()
        self.unregistNotificationCenter()
        WebSpeechViewController.instance = nil
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        upperButtonBar.configureCompactBackButton(for: self)
        syncReaderPlaybackControls()
        StorySpeaker.shared.AddDelegate(delegate: self)
        self.navigationController?.navigationBar.backgroundColor = UIColor.clear
        applyTheme()
    }
    
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.resumeTheme()
        audioColors.setActive(false)
        self.cancelScrollFollowSuspend()
        StorySpeaker.shared.RemoveDelegate(delegate: self)
        self.displayTopAndDownComponents(animated: false)
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        upperButtonBar.restoreBackButtonDisplay()
        self.clearSearchView()
    }

    override func updateViewConstraints() {
        if isReaderInterfaceHidden {
            updateFullscreenViewportConstraints()
        }
        super.updateViewConstraints()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if isReaderInterfaceHidden { view.setNeedsUpdateConstraints() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if isReaderInterfaceHidden, lastFullscreenViewportBounds != view.bounds {
            updateFullscreenViewportConstraints()
        }
        self.forceUpdateUpperButtons()
    }


    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncReaderPlaybackControls()
        updateReaderColorOptions()
        audioColors.setActive(true)
        self.upperButtonBar.restartProbes()
        self.isUpperRightButtonsChanged = true
        // 画面が一度ナビゲーション階層から外れている間に設定変更が起きても、
        // 表示復帰後に現在のボタン設定で確実に再構築する。
        self.forceUpdateUpperButtons()
    }

    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        if segue.identifier == "WebViewToEditUserTextSegue" {
            if let nextViewController = segue.destination as? EditBookViewController {
                nextViewController.targetNovelID = RealmStoryBulk.StoryIDToNovelID(storyID: StorySpeaker.shared.storyID)
            }
        }else if segue.identifier == "WebViewReaderToNovelDetailViewPushSegue" {
            guard let nextViewController = segue.destination as? NovelDetailViewController else { return }
            nextViewController.novelID = RealmStoryBulk.StoryIDToNovelID(storyID: StorySpeaker.shared.storyID)
        }
    }
    
    func registNotificationCenter() {
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: StorefrontFeaturePolicy.changed, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.isUpperRightButtonsChanged = true
            self.updateReaderColorOptions()
            self.forceUpdateUpperButtons()
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: UIApplication.didBecomeActiveNotification, queue: .main) { [weak self] _ in
            guard let self, self.viewIfLoaded?.window != nil else { return }
            self.audioColors.setActive(true)
            self.syncReaderPlaybackControls()
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: UIApplication.didEnterBackgroundNotification, queue: .main) { [weak self] _ in
            self?.audioColors.setActive(false)
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: VoicevoxCacheAvailabilityChanges.notification, queue: .main) { [weak self] _ in
            self?.audioColors.refreshCacheAvailability()
        }

        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: VoicevoxCacheGenerator.progressDidChangeNotification, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.syncPreGeneratedAudioControls(generatingNovelID: VoicevoxCacheGenerator.shared.runningNovelID)
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.BarButtonSpacingChanged, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperButtonBar.restartProbes()
            self.isUpperRightButtonsChanged = true
            self.forceUpdateUpperButtons()
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.SpeechViewRightTopButtonTitleChanged, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperButtonBar.restartProbes()
            self.isUpperRightButtonsChanged = true
            self.forceUpdateUpperButtons()
        }

        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: UIContentSizeCategory.didChangeNotification, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperButtonBar.restartProbes()
            self.isUpperRightButtonsChanged = true
            self.forceUpdateUpperButtons()
        }
    }
    func unregistNotificationCenter() {
        NovelSpeakerNotificationTool.removeObserver(selfObject: ObjectIdentifier(self))
    }
    func forceUpdateUpperButtons() {
        DispatchQueue.main.async {
            RealmUtil.RealmBlock { (realm) -> Void in
                let storyID = StorySpeaker.shared.storyID
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))?.RemoveRealmLink(), let buttonSettings = RealmGlobalState.GetInstanceWith(realm: realm)?.GetSpeechViewButtonSetting() else { return }
                self.assignUpperButtons(novelID: novel.novelID, novelType: novel.type, aliveButtonSettings: buttonSettings)
            }
            self.assignBottomButtons()
        }
    }

    // 画面下部のボタン群を作り直す。設定が全部OFFなら何も表示しない(バー自体を消す)。
    // viewDidLayoutSubviews からも呼ばれるので、同じ内容なら何もしないで返す
    // (でないと「作り直す→レイアウトが走る→また呼ばれる」で無限に回る)。
    func assignBottomButtons() {
        DispatchQueue.main.async {
            let isPlayng = StorySpeaker.shared.isPlayng
            let info:(novelID:String, novelType:NovelType, settings:[SpeechViewButtonSetting], overlaps:Bool)? = RealmUtil.RealmBlock { (realm) -> (novelID:String, novelType:NovelType, settings:[SpeechViewButtonSetting], overlaps:Bool)? in
                let storyID = StorySpeaker.shared.storyID
                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))?.RemoveRealmLink(),
                      let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return nil }
                return (novelID: novel.novelID, novelType: novel.type, settings: globalState.GetSpeechViewBottomButtonSetting(), overlaps: globalState.isSpeechViewBottomButtonOverlapsChapterBar)
            }
            guard let info = info else { return }
            let signature = "\(StorefrontFeaturePolicy.allowsOptionalFeatures)/\(info.novelID)/\(info.novelType)/\(info.overlaps)/\(isPlayng)/\(NovelSpeakerUtility.GetBarButtonItemSpacing())/" + info.settings.map({ "\($0.type.rawValue):\($0.isOn)" }).joined(separator: ",")
            if self.currentBottomButtonSignature == signature { return }
            self.currentBottomButtonSignature = signature

            self.bottomButtonBar?.removeFromSuperview()
            self.bottomButtonBar = nil
            self.bottomStartStopButton = nil
            self.bottomSkipBackwardButton = nil
            self.bottomSkipForwardButton = nil
            self.bottomVoicevoxCacheGenerationButtonItem = nil
            if info.settings.contains(where: { $0.isOn }) == false { return }

            let buttons = self.createSpeechViewButtonArray(novelID: info.novelID, novelType: info.novelType, aliveButtonSettings: info.settings, buttonSize: 28, isForBottomBar: true)
            if buttons.isEmpty { return }

            let bar = SpeechViewBottomButtonBar()
            self.view.addSubview(bar)
            self.view.bringSubviewToFront(bar)
            bar.setButtons(buttons)
            let safeAreaGuide = self.view.safeAreaLayoutGuide
            var constraints:[NSLayoutConstraint] = [
                bar.leadingAnchor.constraint(greaterThanOrEqualTo: safeAreaGuide.leadingAnchor, constant: 8),
                bar.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaGuide.trailingAnchor, constant: -8),
                bar.centerXAnchor.constraint(equalTo: safeAreaGuide.centerXAnchor),
            ]
            if info.overlaps {
                // ページ送りのバーに重ねる(本文は最大限広いが、ページ送り/スライダは押せなくなる)
                constraints.append(bar.centerYAnchor.constraint(equalTo: self.previousChapterButton.centerYAnchor))
            }else{
                // ページ送りのバーの上に出す(ページ送りは押せるが、本文が少し隠れる)
                constraints.append(bar.bottomAnchor.constraint(equalTo: self.previousChapterButton.topAnchor, constant: -4))
            }
            NSLayoutConstraint.activate(constraints)
            self.bottomButtonBar = bar
            self.applyTheme()
        }
    }
    // background から redume した時に何故かWebViewの中身が空(真っ白)になる事があるぽいのでそれに対抗するために redume した時に呼ばれて再描画？する関数を用意しておきます。(´・ω・`)
    @objc func RedisplayWebView() {
        let storyID = StorySpeaker.shared.storyID
        let viewType = currentViewTypeCache
        if viewType == .webViewVertical || viewType == .webViewVertical2Column || viewType == .webViewHorizontal {
            webSpeechTool.checkGeneratedReaderOnResume(keep: { _ in }, recover: { [weak self] in
                guard let self, StorySpeaker.shared.storyID == storyID, self.currentViewTypeCache == viewType else { return }
                if viewType == .webViewVertical2Column {
                    // 2段の境目を座標で探さず、以前と同じく保存済みの発話位置で開き直す。
                    RealmUtil.RealmBlock { realm in
                        if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID) {
                            self.loadStoryWithoutStorySpeakerWith(story: story)
                        }
                    }
                } else {
                    self.redisplayUsingViewportPoint(storyID: storyID)
                }
            })
            return
        }
        redisplayUsingViewportPoint(storyID: storyID)
    }

    private func redisplayUsingViewportPoint(storyID: String) {
        // MEMO: getCurrentDisplayLocation() でスクロールする起点を取得して、
        // overrideLocation にそれを渡す事で再表示しながら「現在表示されている部分へスクロールする」ようになるんだけれど……
        // WebViewOriginal みたいなのだと表示されている部分を検出できない可能性があるのよね。(´・ω・`)
        // あと、縦書きの時は1文字分ズレてしまうので、検出する時の xRaito と
        // スクロールする時の Raito を少し変える事で怪しく回避しようとしてるんだけど、
        // まぁ文字の大きさによって失敗するんよなこの方法だと
        let xRaito:Double
        let yRaito:Double
        let scrollRaito:Double
        if self.currentViewTypeCache == .webViewVertical {
            xRaito = 0.99
            yRaito = 0.5
            scrollRaito = 0.95
        }else{
            xRaito = 0.5
            yRaito = 0.01
            scrollRaito = 0.95
        }
        self.webSpeechTool.getCurrentDisplayLocation(xRatio: xRaito, yRatio: yRaito) { currentDisplayLocation in
            guard StorySpeaker.shared.storyID == storyID else { return }
            RealmUtil.RealmBlock { realm in
                if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID) {
                    self.loadStoryWithoutStorySpeakerWith(story: story, overrideLocation: currentDisplayLocation, scrollRatio: scrollRaito)
                }
            }
        }
    }

    func StopObservers() {
        if let token = self.novelObserverToken {
            StorySpeaker.shared.RemoveUpdateReadDateWithoutNotifiningToken(token: token)
        }
        novelObserverToken = nil
        storyObserverToken = nil
        displaySettingObserverToken = nil
        globalStateObserverToken = nil
    }
    func RestartObservers() {
        StopObservers()
        observeDispaySetting()
        let storyID = StorySpeaker.shared.storyID
        observeStory(storyID: storyID)
        observeNovel(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))
        observeGlobalState()
    }
    
    func applyChapterListChange() {
        let storyID = StorySpeaker.shared.storyID
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: storyID)
        var lastChapterNumber:Int = self.lastChapterNumber
        if lastChapterNumber <= 0 {
            RealmUtil.RealmBlock { (realm) -> Void in
                lastChapterNumber = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.lastChapterNumber ?? -1
            }
            if lastChapterNumber <= 0 {
                return
            }
            self.lastChapterNumber = lastChapterNumber
        }
        DispatchQueue.main.async {
            if chapterNumber <= 1 {
                self.previousChapterButton.isEnabled = false
            }else{
                self.previousChapterButton.isEnabled = true
            }
            if chapterNumber < lastChapterNumber {
                self.nextChapterButton.isEnabled = true
            }else{
                self.nextChapterButton.isEnabled = false
            }
            self.chapterSlider.minimumValue = 1.0
            self.chapterSlider.maximumValue = Float(lastChapterNumber) + Float(0.01)
            self.chapterSlider.value = Float(chapterNumber)
            
            // 「3/10」だけでは VoiceOver で何を指すのか分からないので、
            // スライダーに名前を、位置には言葉にした値を持たせる。
            let positionText = String(format: NSLocalizedString(
                "ChapterPosition_AccessibilityValueFormat", comment: "全%2$dページ中%1$dページ目"),
                chapterNumber, lastChapterNumber)
            self.chapterSlider.accessibilityLabel = NSLocalizedString("ChapterSlider_AccessibilityLabel", comment: "ページ")
            self.chapterSlider.accessibilityValue = positionText
            self.chapterPositionLabel.accessibilityLabel = positionText
            self.chapterPositionLabel.text = "\(chapterNumber)/\(lastChapterNumber)"
            self.chapterPositionLabel.sizeToFit()
            if self.view.subviews.contains(self.chapterPositionLabel) {
                if let constraint = self.chapterPositionLabelWidthConstraint {
                    self.chapterPositionLabel.removeConstraint(constraint)
                }
                self.chapterPositionLabelWidthConstraint = self.chapterPositionLabel.widthAnchor.constraint(equalToConstant: self.chapterPositionLabel.frame.width)
                self.chapterPositionLabelWidthConstraint?.isActive = true
            }
        }
    }

    func createUIComponents(webView:WKWebView) {
        let safeAreaGuide:UILayoutGuide
        if #available(iOS 11.0, *) {
            safeAreaGuide = self.view.safeAreaLayoutGuide
        } else {
            safeAreaGuide = self.view.layoutMarginsGuide
        }

        self.view.addSubview(previousChapterButton)
        self.view.addSubview(nextChapterButton)
        self.view.addSubview(chapterSlider)
        self.view.addSubview(chapterPositionLabel)
        if #available(iOS 13.0, *), let img = UIImage(systemName: "arrowtriangle.left.fill", withConfiguration: UIImage.SymbolConfiguration(scale: .large)) {
            previousChapterButton.setImage(img, for: .normal)
        } else {
            previousChapterButton.setTitle("◀", for: .normal)
        }
        previousChapterButton.sizeToFit()
        previousChapterButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .title1)
        previousChapterButton.titleLabel?.adjustsFontForContentSizeCategory = true
        previousChapterButton.accessibilityLabel = NSLocalizedString("SpeechViewController_PreviousChapterButton_VoiceOverTitle", comment: "前のページ")
        previousChapterButton.addTarget(self, action: #selector(previousChapterButtonClicked(_:)), for: .touchUpInside)
        previousChapterButton.translatesAutoresizingMaskIntoConstraints = false
        
        if #available(iOS 13.0, *), let img = UIImage(systemName: "arrowtriangle.right.fill", withConfiguration: UIImage.SymbolConfiguration(scale: .large)) {
            nextChapterButton.setImage(img, for: .normal)
        } else {
            nextChapterButton.setTitle("▶", for: .normal)
        }
        nextChapterButton.sizeToFit()
        nextChapterButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .title1)
        nextChapterButton.titleLabel?.adjustsFontForContentSizeCategory = true
        nextChapterButton.accessibilityLabel = NSLocalizedString("SpeechViewController_NextChapterButton_VoiceOverTitle", comment: "次のページ")
        nextChapterButton.addTarget(self, action: #selector(nextChapterButtonClicked(_:)), for: .touchUpInside)
        nextChapterButton.translatesAutoresizingMaskIntoConstraints = false
        
        chapterSlider.translatesAutoresizingMaskIntoConstraints = false
        chapterSlider.addTarget(self, action: #selector(chapterSliderValueChanged(_:)), for: .valueChanged)

        chapterPositionLabel.adjustsFontForContentSizeCategory = true
        chapterPositionLabel.translatesAutoresizingMaskIntoConstraints = false
        chapterPositionLabel.font = UIFont.preferredFont(forTextStyle: .body)
        applyChapterListChange()
        
        self.previousChapterBottomConstraint = previousChapterButton.bottomAnchor.constraint(equalTo: safeAreaGuide.bottomAnchor, constant: -8)
        NSLayoutConstraint.activate([
            self.previousChapterBottomConstraint!,
            self.chapterSlider.centerYAnchor.constraint(equalTo: self.previousChapterButton.centerYAnchor),
            self.previousChapterButton.leftAnchor.constraint(equalTo: safeAreaGuide.leftAnchor, constant: 16),
            self.chapterSlider.leftAnchor.constraint(equalTo: self.previousChapterButton.rightAnchor, constant: 8),
            self.nextChapterButton.centerYAnchor.constraint(equalTo: self.previousChapterButton.centerYAnchor),
            self.nextChapterButton.leftAnchor.constraint(equalTo: self.chapterSlider.rightAnchor, constant: 8),
            self.chapterPositionLabel.centerYAnchor.constraint(equalTo: self.previousChapterButton.centerYAnchor),
            self.chapterPositionLabel.leftAnchor.constraint(equalTo: self.nextChapterButton.rightAnchor, constant: 8),
            self.chapterPositionLabel.rightAnchor.constraint(equalTo: safeAreaGuide.rightAnchor, constant: -16),
            self.previousChapterButton.widthAnchor.constraint(equalToConstant: 40),
            self.nextChapterButton.widthAnchor.constraint(equalToConstant: 40),
        ])
        
        webView.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(webView)
        let scrollPullAndFireHandler =  ScrollPullAndFireHandler(parent: self.view, scrollView: webView.scrollView, behavior: .horizontal)
        scrollPullAndFireHandler.invokeMethod = { isForward in
            switch isForward {
            case true:
                RealmUtil.RealmBlock { (realm) -> Void in
                    StorySpeaker.shared.LoadNextChapter(realm: realm)
                }
            case false:
                RealmUtil.RealmBlock { (realm) -> Void in
                    StorySpeaker.shared.LoadPreviousChapter(realm: realm, moveReadingPointToLast: true)
                }
            }
        }
        scrollPullAndFireHandler.userScrollBeganHandler = { [weak self] in
            guard let self = self else { return }
            let second = self.scrollFollowSuspendSecond()
            if second <= 0 { return }
            self.suspendScrollFollow(second: second)
        }
        scrollPullAndFireHandler.userScrollEndedHandler = { [weak self] in
            guard let self = self else { return }
            // 指を離した時点から測り直す。
            self.suspendScrollFollow(second: self.scrollFollowSuspendSecond())
        }
        self.scrollPullAndFireHandler = scrollPullAndFireHandler

        // 長押しで「ここから発話開始」を出すために、長押し開始で一時停止を始める。
        let longPressRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(self.handleSpeakFromHereLongPress(_:)))
        longPressRecognizer.minimumPressDuration = 0.3
        longPressRecognizer.cancelsTouchesInView = false
        longPressRecognizer.delaysTouchesBegan = false
        longPressRecognizer.delegate = self
        webView.addGestureRecognizer(longPressRecognizer)
        self.speakFromHereLongPressRecognizer = longPressRecognizer
        (webView as? CustomWKWebView)?.speakFromHereSelector = #selector(self.speakFromHere(sender:))
        (webView as? CustomWKWebView)?.speakFromHereTarget = self
        normalWebConstraints = [
            webView.topAnchor.constraint(equalTo: safeAreaGuide.topAnchor, constant: 8),
            webView.bottomAnchor.constraint(equalTo: previousChapterButton.topAnchor, constant: -8),
            webView.leftAnchor.constraint(equalTo: safeAreaGuide.leftAnchor, constant: 8),
            webView.rightAnchor.constraint(equalTo: safeAreaGuide.rightAnchor, constant: -8),
        ]
        NSLayoutConstraint.activate(normalWebConstraints)
        fullscreenWebConstraints = [
            webView.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
            webView.leftAnchor.constraint(equalTo: view.leftAnchor, constant: 8),
            webView.rightAnchor.constraint(equalTo: view.rightAnchor, constant: -8),
        ]
        
        let toggleInterfaceButton = UIButton()
        toggleInterfaceButton.translatesAutoresizingMaskIntoConstraints = false
        toggleInterfaceButton.isAccessibilityElement = true
        toggleInterfaceButton.accessibilityIdentifier = "WebReaderToggleInterface"
        //toggleInterfaceButton.backgroundColor = foregroundColor
        //toggleInterfaceButton.setTitleColor(backgroundColor, for: .normal)
        //toggleInterfaceButton.layer.cornerRadius = 3
        //toggleInterfaceButton.layer.borderWidth = 2
        //toggleInterfaceButton.layer.borderColor = foregroundColor.cgColor
        toggleInterfaceButton.clipsToBounds = true
        toggleInterfaceButton.addTarget(self, action: #selector(toggleInterfaceButtonClicked), for: .touchUpInside)
        self.toggleInterfaceButton = toggleInterfaceButton
        self.view.addSubview(toggleInterfaceButton)
        self.view.bringSubviewToFront(toggleInterfaceButton)
        self.view.sendSubviewToBack(webView)
        NSLayoutConstraint.activate([
            toggleInterfaceButton.bottomAnchor.constraint(equalTo: previousChapterButton.topAnchor, constant: -25),
            toggleInterfaceButton.rightAnchor.constraint(equalTo: safeAreaGuide.rightAnchor, constant: -25),
        ])
        assignHideToToggleInterfaceButton()
    }
    
    static func createInjectScriptAtDocumentStart(myScriptNamespace:String) -> String{
        return """
            \(myScriptNamespace) = {
                webkit: window.webkit
            };
            """
    }
    static func createInjectScriptAtDocumentEnd(myScriptNamespace:String) -> String{
        return """
            var console = {
                log: function(...args){
                    \(myScriptNamespace).webkit.messageHandlers.logging.postMessage(args);
                }
            };
            """
    }

    static func createWkWebViewWithUserContentController(handler:WebSpeechViewController, myScriptNamespace:String) -> CustomWKWebView {
        let injectScriptAtDocumentStart = createInjectScriptAtDocumentStart(myScriptNamespace:myScriptNamespace)
        let userScriptAtDocumentStart = WKUserScript(source: injectScriptAtDocumentStart, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        let injectScriptAtDocumentEnd = createInjectScriptAtDocumentEnd(myScriptNamespace:myScriptNamespace)
        let userScriptAtDocumentEnd = WKUserScript(source: injectScriptAtDocumentEnd, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(userScriptAtDocumentStart)
        config.userContentController.addUserScript(userScriptAtDocumentEnd)
        config.userContentController.add(handler, name: "logging")
        NovelSpeakerUtility.ApplyPrivacyTrackingBlockRuleIfNeeded(to: config)
        return CustomWKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 1024), configuration: config)
    }

    // WkWebView の JavaScript からのイベントを受け取るメッセージハンドラ
    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        switch message.name {
        case "logging":
            print("WebViewConsole:", JavaScriptAnyToString(body: message.body))
        case "tapEvent":
            print("tapEvent from JavaScript");
        default:
            break
        }
    }
    func JavaScriptAnyToString(body:Any) -> String {
        if let number = body as? NSNumber {
            return "\(number)"
        }
        if let string = body as? String {
            return "\"\(string)\""
        }
        if let date = body as? NSDate {
            return "\(date)"
        }
        if let array = body as? NSArray {
            return array.reduce("[") { current, body in
                return current + (current.count <= 1 ? "" : ", ") + JavaScriptAnyToString(body: body)
            } + "]"
        }
        if let dictionary = body as? NSDictionary {
            return dictionary.reduce("{\n") { current, element in
                return current + (current.count <= 2 ? "" : "\n") + "  \(JavaScriptAnyToString(body: element.key)): \(JavaScriptAnyToString(body: element.value))"
            } + "\n}"
        }
        if body is NSNull {
            return "null"
        }
        return "unknown(\(String(describing: body))"
    }

    override var prefersStatusBarHidden: Bool {
        isReaderInterfaceHidden || super.prefersStatusBarHidden
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        isReaderInterfaceHidden || super.prefersHomeIndicatorAutoHidden
    }

    private func updateFullscreenViewportConstraints() {
        guard fullscreenWebConstraints.count == 4 else { return }
        let bounds = view.bounds
        lastFullscreenViewportBounds = bounds
        let occlusions: [CGRect]?
        if #available(iOS 27.1, *) {
            occlusions = view.reservedRegions(kind: .occlusion).map(\.frame)
        } else {
            occlusions = nil
        }
        let insets = WebReaderFullscreenViewport.insets(bounds: bounds, occlusions: occlusions, safeArea: view.safeAreaInsets)
        for (constraint, constant) in zip(fullscreenWebConstraints, [insets.top, -insets.bottom, insets.left, -insets.right]) {
            if constraint.constant != constant { constraint.constant = constant }
        }
    }

    private func updateReaderFullscreenLayout(hidden: Bool) {
        guard let webView = textWebView else { return }
        if hidden {
            if normalScrollAdjustment == nil {
                normalScrollAdjustment = webView.scrollView.contentInsetAdjustmentBehavior
                normalScrollInsets = webView.scrollView.contentInset
            }
            NSLayoutConstraint.deactivate(normalWebConstraints)
            updateFullscreenViewportConstraints()
            NSLayoutConstraint.activate(fullscreenWebConstraints)
            view.setNeedsUpdateConstraints()
            webView.scrollView.contentInsetAdjustmentBehavior = .never
            webView.scrollView.contentInset = .zero
        } else {
            NSLayoutConstraint.deactivate(fullscreenWebConstraints)
            NSLayoutConstraint.activate(normalWebConstraints)
            if let adjustment = normalScrollAdjustment { webView.scrollView.contentInsetAdjustmentBehavior = adjustment }
            if let insets = normalScrollInsets { webView.scrollView.contentInset = insets }
            normalScrollAdjustment = nil
            normalScrollInsets = nil
        }
        // 次章のHTMLも、現在の全画面状態で生成する。
        webSpeechTool.isReaderFullscreen = hidden
        setNeedsStatusBarAppearanceUpdate()
        navigationController?.setNeedsStatusBarAppearanceUpdate()
        tabBarController?.setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        navigationController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        tabBarController?.setNeedsUpdateOfHomeIndicatorAutoHidden()
        view.setNeedsLayout()
    }

    private func setReaderTabBarHidden(_ hidden: Bool, animated: Bool) {
        guard let controller = tabBarController else { return }
        if hidden && normalTabBarHidden == nil {
            if #available(iOS 18.0, *) {
                normalTabBarHidden = controller.isTabBarHidden
            } else {
                normalTabBarHidden = controller.tabBar.isHidden
            }
        }
        let target = hidden ? true : (normalTabBarHidden ?? false)
        if #available(iOS 18.0, *) {
            controller.setTabBarHidden(target, animated: animated)
        } else {
            controller.tabBar.isHidden = target
        }
        if !hidden { normalTabBarHidden = nil }
    }

    func hideTopAndDownComponents(animated:Bool = false, animateCompletion: (()->Void)? = nil) {
        isReaderInterfaceHidden = true
        updateReaderFullscreenLayout(hidden: true)
        bottomButtonBar?.isHidden = true
        if let bottomConstraint = self.previousChapterBottomConstraint {
            bottomConstraint.isActive = false
        }
        
        UIView.transition(with: self.view, duration: animated ? TimeInterval(UINavigationController.hideShowBarDuration) : 0, options: .curveEaseOut) {
            if let topConstraint = self.previousChapterTopConstraint { topConstraint.isActive = false }
            let safeAreaGuide:UILayoutGuide
            if #available(iOS 11.0, *) {
                safeAreaGuide = self.view.safeAreaLayoutGuide
            } else {
                safeAreaGuide = self.view.layoutMarginsGuide
            }
            self.previousChapterTopConstraint = self.previousChapterButton.topAnchor.constraint(equalTo: safeAreaGuide.bottomAnchor)
            self.previousChapterTopConstraint?.isActive = true
            self.previousChapterButton.isHidden = true
            self.nextChapterButton.isHidden = true
            self.chapterSlider.isHidden = true
            self.chapterPositionLabel.isHidden = true
            self.navigationController?.setNavigationBarHidden(true, animated: animated)
            self.setReaderTabBarHidden(true, animated: animated)
        } completion: { finished in
            self.view.layoutIfNeeded()
            self.webSpeechTool.updateReaderFullscreenStyle { animateCompletion?() }
        }
        self.assignDisplayToToggleInterfaceButton()
    }
    func displayTopAndDownComponents(animated:Bool = false, animateCompletion: (()->Void)? = nil) {
        isReaderInterfaceHidden = false
        updateReaderFullscreenLayout(hidden: false)
        bottomButtonBar?.isHidden = false
        if let topConstraint = self.previousChapterTopConstraint {
            topConstraint.isActive = false
        }
        UIView.transition(with: self.view, duration: animated ? TimeInterval(UINavigationController.hideShowBarDuration) : 0, options: .curveEaseOut) {
            if let bottomConstraint = self.previousChapterBottomConstraint { bottomConstraint.isActive = false }
            let safeAreaGuide:UILayoutGuide
            if #available(iOS 11.0, *) {
                safeAreaGuide = self.view.safeAreaLayoutGuide
            } else {
                safeAreaGuide = self.view.layoutMarginsGuide
            }
            self.previousChapterBottomConstraint = self.previousChapterButton.bottomAnchor.constraint(equalTo: safeAreaGuide.bottomAnchor, constant: -8)
            self.previousChapterBottomConstraint?.isActive = true
            self.previousChapterButton.isHidden = false
            self.nextChapterButton.isHidden = false
            self.chapterSlider.isHidden = false
            self.chapterPositionLabel.isHidden = false

            self.navigationController?.setNavigationBarHidden(false, animated: animated)
            self.setReaderTabBarHidden(false, animated: animated)
        } completion: { finished in
            self.view.layoutIfNeeded()
            self.webSpeechTool.updateReaderFullscreenStyle { animateCompletion?() }
        }
        self.assignHideToToggleInterfaceButton()
    }

    func loadStoryWithoutStorySpeakerWith(story:Story, overrideLocation:Int? = nil, scrollRatio: Double? = nil) {
        NiftyUtility.DispatchSyncMainQueue {
            self.clearSearchView()
            self.audioColors.setDocument(nil, story: nil)
        }
        guard let webView = self.textWebView else { return }
        RealmUtil.RealmBlock { realm in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: story.novelID) else { return }
            let displaySetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm)
            let readLocation = story.readLocation(realm: realm)
            if self.currentViewTypeCache != displaySetting?.viewType {
                self.currentViewTypeCache = displaySetting?.viewType
                DispatchQueue.main.async {
                    self.isUpperRightButtonsChanged = true
                    self.currentBottomButtonSignature = nil
                    self.assignBottomButtons()
                }
            }
            let novelTitle = novel.title
            DispatchQueue.main.async {
                self.title = novelTitle
            }
            if let lastChapterNumber = novel.lastChapterNumber {
                self.lastChapterNumber = lastChapterNumber
            }
            let aliveButtonSettings = RealmGlobalState.GetInstanceWith(realm: realm)?.GetSpeechViewButtonSetting() ?? SpeechViewButtonSetting.defaultSetting
            self.assignUpperButtons(novelID: novel.novelID, novelType: novel.type, aliveButtonSettings: aliveButtonSettings)
            self.webViewDisplayWholeText = nil
            if story.url.count > 0, novel.type == .URL, let url = URL(string: story.url), displaySetting?.viewType == .webViewOriginal {
                self.isNeedCollectDisplayLocation = true
                let siteInfoArray = StoryHtmlDecoder.shared.SearchSiteInfoArrayFrom(urlString: story.url)
                let request = URLRequest(url: url)
                self.webSpeechTool.loadUrl(webView: webView, request: request, siteInfoArray: siteInfoArray, completionHandler: {
                    self.webSpeechTool.getSpeechText { text in
                        self.webViewDisplayWholeText = text
                    }
                    //self.webSpeechTool.hideNotPageElement {
                    self.webSpeechTool.highlightSpeechLocation(location: readLocation, length: 1) {
                        if let overrideLocation = overrideLocation, overrideLocation >= 0 {
                            self.webSpeechTool.scrollToIndex(location: overrideLocation, length: 1, scrollRatio: scrollRatio ?? 0.5)
                        }else{
                            self.webSpeechTool.scrollToIndex(location: readLocation, length: 1, scrollRatio: 0.3)
                        }
                    }
                    //}
                })
                return
            }
            if let type = displaySetting?.viewType, type == .webViewHorizontal || type == .webViewVertical || type == .webViewVertical2Column {
                self.scrollPullAndFireHandler?.setupFor(scrollBehavior: type == .webViewVertical ? .vertical : .horizontal)
                if story.chapterNumber <= 1 {
                    self.scrollPullAndFireHandler?.isBackwardEnabled = false
                }else{
                    self.scrollPullAndFireHandler?.isBackwardEnabled = true
                }
                if let lastChapterNumber = novel.lastChapterNumber, lastChapterNumber == story.chapterNumber {
                    self.scrollPullAndFireHandler?.isForwardEnabled = false
                }else{
                    self.scrollPullAndFireHandler?.isForwardEnabled = true
                }
            }
            self.isNeedCollectDisplayLocation = false
            let (fg, bg) = getForegroundBackgroundColor()
            let font = displaySetting?.font
            let viewType = displaySetting?.viewType
            let lineSpacingDisplayValue = displaySetting?.lineSpacingDisplayValue
            DispatchQueue.main.async {
                self.webSpeechTool.applyFromNovelSpeakerString(webView: webView, content: story.content, foregroundColor: fg, backgroundColor: bg, font: font, viewType: viewType, lineSpacingDisplayValue: lineSpacingDisplayValue, baseURL: nil) {
                    self.updateReaderColorOptions()
                    self.audioColors.setDocument(self.webSpeechTool.audioColorDocument, story: story)
                    self.webSpeechTool.highlightSpeechLocation(location: readLocation, length: 1) {
                        let measured = (overrideLocation ?? 0) > 0
                        let index = measured ? (overrideLocation ?? readLocation) : readLocation
                        self.webSpeechTool.scrollToIndex(location: index, length: 1, scrollRatio: measured ? (scrollRatio ?? 0.5) : 0.3)
                    }
                }
            }
        }
    }
    
    func loadNovelWith(realm:Realm, story:Story, webView:WKWebView) {
        webView.loadHTMLString("<html><body class='NovelSpeakerBody'>\(NSLocalizedString("SpeechViewController_NowLoadingText", comment: "本文を読込中……"))</body></html>", baseURL: nil)
        let started=ProcessInfo.processInfo.systemUptime
        StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true) { story in
            let elapsed=ProcessInfo.processInfo.systemUptime-started
            if elapsed>=1 {AppInformationLogger.AddLog(message:"本文表示前の読み上げ準備に時間がかかりました",appendix:["elapsedMs":String(Int(elapsed*1000)),"page":String(story.chapterNumber),"characters":String(story.content.count)],isForDebug:true)}
            self.loadStoryWithoutStorySpeakerWith(story: story)
        }
    }
    
    func loadFirstContentWith(realm:Realm, storyID:String?, webView:WKWebView) {
        guard let storyID = storyID, let targetStory = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID) else {
            webView.loadHTMLString("<html><body class='NovelSpeakerBody'>\( NSLocalizedString("SpeechViewController_NowLoadingText", comment: "本文を読込中……"))</body></html>", baseURL: nil)
            return
        }
        loadNovelWith(realm: realm, story: targetStory, webView: webView)
    }
    
    func checkDummySpeechFinished() {
        if StorySpeaker.shared.isDummySpeechAlive() {
            DispatchQueue.main.async {
                let dialog = NiftyUtility.EasyDialogBuilder(self).text(content: NSLocalizedString("SpeechViewController_WaitingSpeakerReady", comment: "話者の準備が整うのを待っています。"))
                    .build()
                dialog.show()
                func waitDummySpeechFinish() {
                    if StorySpeaker.shared.isDummySpeechAlive() == false {
                        DispatchQueue.main.async {
                            dialog.dismiss(animated: false, completion: nil)
                        }
                        return
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        waitDummySpeechFinish()
                    }
                }
                waitDummySpeechFinish()
            }
        }
    }
    
    override var childForStatusBarStyle: UIViewController? {
        return nil
    }
    // スタイルを保持する変数（初期値はデフォルト）
    var currentStatusBarStyle: UIStatusBarStyle = .default

    // システムがステータスバーの色を尋ねてきたときにこの変数を返す
    override var preferredStatusBarStyle: UIStatusBarStyle {
        return currentStatusBarStyle
    }

    func applyThemeColor(backgroundColor:UIColor, foregroundColor:UIColor, indicatorStyle:UIScrollView.IndicatorStyle, barStyle:UIBarStyle) {
        self.bottomButtonBar?.applyThemeColor(backgroundColor: backgroundColor, foregroundColor: foregroundColor)
        
        self.view.backgroundColor = backgroundColor;
        if #available(iOS 13.0, *) {
            // nothing.
        }else{
            self.nextChapterButton.backgroundColor = backgroundColor
            self.nextChapterButton.setTitleColor(self.view.tintColor, for: .normal)
            self.nextChapterButton.setTitleColor(self.view.tintColor.withAlphaComponent(0.5), for: .disabled)
            self.previousChapterButton.backgroundColor = backgroundColor
            self.previousChapterButton.setTitleColor(self.view.tintColor, for: .normal)
            self.previousChapterButton.setTitleColor(self.view.tintColor.withAlphaComponent(0.5), for: .disabled)
        }
        self.chapterSlider.backgroundColor = backgroundColor
        self.chapterPositionLabel.backgroundColor = backgroundColor
        self.chapterPositionLabel.textColor = foregroundColor
        self.tabBarController?.tabBar.barTintColor = backgroundColor
        // タブの背景色はbarTintColorに任せる。UIViewの背景を塗ると、
        // 側面表示でタブや戻るボタンの上に不透明な領域が残る。
        self.tabBarController?.tabBar.backgroundColor = .clear
        self.navigationController?.navigationBar.barTintColor = backgroundColor
        self.navigationController?.navigationBar.titleTextAttributes = [NSAttributedString.Key.foregroundColor: foregroundColor]
        // ステータスバーの色を指定する
        self.navigationController?.navigationBar.barStyle = barStyle
        if barStyle == .black {
            currentStatusBarStyle = .lightContent
        } else {
            currentStatusBarStyle = .default
        }
        // ステータスバーの色を指定する
        self.navigationController?.navigationBar.barStyle = barStyle
        // WebView にはCSSで注入する
        applyFgBgColorToWebView(foregroundColor: foregroundColor, backgroundColor: backgroundColor)
        // 引っ張って次ページへ移動の奴にも色を設定する
        self.scrollPullAndFireHandler?.setColor(foreground: foregroundColor, background: backgroundColor)

        // navigation bar の appearance を変更する
        let appearance = UINavigationBarAppearance()
        // 1. 背景を不透明（Opaque）に設定し、背景色を指定
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = backgroundColor
        // 2. タイトルの色を設定
        appearance.titleTextAttributes = [.foregroundColor: foregroundColor]
        // 3. 全ての状態（通常時・スクロール時）に同じ外観を適用する
        self.navigationController?.navigationBar.standardAppearance = appearance
        self.navigationController?.navigationBar.scrollEdgeAppearance = appearance
        self.navigationController?.navigationBar.compactAppearance = appearance
        
        // 【重要】ステータスバーの外観更新を明示的に要求する
        self.setNeedsStatusBarAppearanceUpdate()
    }
    
    func getForegroundBackgroundColor() -> (UIColor, UIColor) {
        var backgroundColor = UIColor.white
        var foregroundColor = UIColor.black
        if #available(iOS 13.0, *) {
            backgroundColor = UIColor.systemBackground
            foregroundColor = UIColor.label
        }
        RealmUtil.RealmBlock { realm in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                if let fgColor = globalState.foregroundColor {
                    foregroundColor = fgColor
                }
                if let bgColor = globalState.backgroundColor {
                    backgroundColor = bgColor
                }
            }
        }
        return (foregroundColor, backgroundColor)
    }
    
    func applyFgBgColorToWebView(foregroundColor:UIColor, backgroundColor:UIColor) {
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
        let cssColorSetting = """
body.NovelSpeakerBody {
    \(foregroundColorCSS);
    \(backgroundColorCSS);
}
"""
        self.webSpeechTool.assignCSS(cssString: cssColorSetting)
    }
    
    func applyTheme() {
        let (foregroundColor, backgroundColor) = getForegroundBackgroundColor()
        var indicatorStyle = UIScrollView.IndicatorStyle.default
        var barStyle = UIBarStyle.default
        
        var red:CGFloat = -1.0
        var green:CGFloat = -1.0
        var blue:CGFloat = -1.0
        var alpha:CGFloat = -1.0
        if backgroundColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            if ((Float(red) + Float(green) + Float(blue)) / 3.0) < 0.5 {
                indicatorStyle = UIScrollView.IndicatorStyle.white
                barStyle = UIBarStyle.black
            }
        }

        applyThemeColor(backgroundColor: backgroundColor, foregroundColor: foregroundColor, indicatorStyle: indicatorStyle, barStyle: barStyle)
    }
    
    func resumeTheme() {
        var backgroundColor = UIColor.white
        var foregroundColor = UIColor.black
        let indicatorStyle = UIScrollView.IndicatorStyle.default
        let barStyle = UIBarStyle.default
        
        if #available(iOS 13.0, *) {
            backgroundColor = UIColor.systemBackground
            foregroundColor = UIColor.label
        }

        applyThemeColor(backgroundColor: backgroundColor, foregroundColor: foregroundColor, indicatorStyle: indicatorStyle, barStyle: barStyle)
    }
    
    // MARK: Realm の Observer 周り
    func observeGlobalState() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            self.globalStateObserverToken = globalState.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .change(_, let propertys):
                    for property in propertys {
                        if property.name == "speechViewButtonSettingArrayData" {
                            DispatchQueue.main.async {
                                self.upperButtonBar.restartProbes()
                                self.isUpperRightButtonsChanged = true
                            }
                            RealmUtil.RealmBlock { (realm) -> Void in
                                let storyID = StorySpeaker.shared.storyID
                                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))?.RemoveRealmLink(), let buttonSettings = RealmGlobalState.GetInstanceWith(realm: realm)?.GetSpeechViewButtonSetting() else { return }
                                self.assignUpperButtons(novelID: novel.novelID, novelType: novel.type, aliveButtonSettings: buttonSettings)
                            }
                        }
                        if property.name == "isEnableSwipeOnStoryView" {
                            // TODO: このオプションどういう扱いにする？横書きと縦書き表示で左右スワイプ上下スワイプの意味が変わるので、「設定タブ」の「小説本文画面での左右スワイプでページめくりが出来るようにする」って文言だと「左右」の意味が固定されちゃってて困る事になる。
                            if let value = property.newValue as? Bool {
                                DispatchQueue.main.async {
                                    if value == true {
                                        //self.assignSwipeRecognizer()
                                    }else{
                                        //self.removeSwipeRecognizer()
                                    }
                                }
                            }
                        }
                    }
                default:
                    break
                }
            })
        }
    }
    
    func observeDispaySetting() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let displaySetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) else { return }
            displaySettingObserverToken = displaySetting.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .change(_, let properties):
                    for property in properties {
                        // ViewType が normal に変わっていたら元画面に戻します。
                        // WARN: ViewType が normal 以外の物は全て WebSpeechViewController で処理できるという仮定を置いているので危険です。
                        if property.name == "m_ViewType", let newValue = property.newValue as? String, newValue == RealmDisplaySetting.ViewType.normal.rawValue {
                            DispatchQueue.main.async {
                                self.navigationController?.popViewController(animated: true)
                            }
                            return
                        }
                        if property.name == "textSizeValue" || property.name == "fontID" || property.name == "lineSpacing" || property.name == "m_ViewType" {
                            DispatchQueue.main.async {
                                RealmUtil.RealmBlock { (realm) -> Void in
                                    guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: StorySpeaker.shared.storyID) else { return }
                                    self.loadStoryWithoutStorySpeakerWith(story: story)
                                }
                            }
                        }
                    }
                case .error(_):
                    break
                case .deleted:
                    break
                }
            })
        }
    }

    func observeStory(storyID:String) {
        if storyObserverBulkStoryID == RealmStoryBulk.StoryIDToBulkID(storyID: storyID) { return }
        self.storyObserverToken = nil
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let storyBulk = RealmStoryBulk.SearchStoryBulkWith(realm: realm, storyID: storyID) else { return }
            storyObserverBulkStoryID = storyBulk.id
            self.storyObserverToken = storyBulk.observe({ [weak self] (change) in
                guard let self = self else { return }
                let targetStoryID = StorySpeaker.shared.storyID
                guard self.storyObserverBulkStoryID == RealmStoryBulk.StoryIDToBulkID(storyID: targetStoryID) else {
                    return
                }
                switch change {
                case .error(_):
                    break
                case .change(_, let properties):
                    for property in properties {
                        // content が書き換わった時のみを監視します。
                        // でないと lastReadDate とかが書き換わった時にも表示の更新が走ってしまいます。
                        let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: targetStoryID)
                        if property.name == "storyListAsset", let newValue = property.newValue as? CreamAsset, let storyArray = RealmStoryBulk.StoryCreamAssetToStoryArray(asset: newValue) {
                            // [Story] に変換できた
                            if let story = RealmStoryBulk.StoryBulkArrayToStory(storyArray: storyArray, chapterNumber: chapterNumber) {
                                // 今開いている Story が書き換えられているぽい
                                if story.chapterNumber == chapterNumber, story.content != self.speakerDisplayWholeText {
                                    self.speakerDisplayWholeText = story.content
                                    DispatchQueue.main.async {
                                        self.loadStoryWithoutStorySpeakerWith(story: story)
                                    }
                                }
                            }else{
                                // 今開いている Story が存在しなかった(恐らくは最後の章を開いていて、その章が削除された)
                                if let lastStory = storyArray.last {
                                    DispatchQueue.main.async {
                                        StorySpeaker.shared.SetStory(story: lastStory, withUpdateReadDate: true)
                                    }
                                }
                            }
                        }
                    }
                case .deleted:
                    break
                }
            })
        }
    }

    func observeNovel(novelID:String) {
        if novelObserverNovelID == RealmStoryBulk.StoryIDToNovelID(storyID: StorySpeaker.shared.storyID) { return }
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return }
            self.lastChapterNumber = novel.lastChapterNumber ?? -1
            novelObserverNovelID = novelID
            self.novelObserverToken = novel.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .error(_):
                    break
                case .change(_, let properties):
                    for property in properties {
                        if property.name == "title", let newValue = property.newValue as? String {
                            DispatchQueue.main.async {
                                self.title = newValue
                            }
                        }
                        if property.name == "m_lastChapterStoryID", let newValue = property.newValue as? String {
                            let chapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: newValue)
                            if chapterNumber > 0 && self.lastChapterNumber != chapterNumber {
                                self.lastChapterNumber = chapterNumber
                                self.applyChapterListChange()
                            }
                        }
                        if property.name == "m_readingChapterStoryID", let newReadingChapterStoryID = property.newValue as? String, newReadingChapterStoryID != StorySpeaker.shared.storyID, self.readingChapterStoryUpdateDate < Date(timeIntervalSinceNow: -1.5) {
                            self.currentReadingStoryIDChangedEventHandler(newReadingStoryID: newReadingChapterStoryID)
                        }
                     }
                case .deleted:
                    break
                }
            })
            if let token = self.novelObserverToken {
                StorySpeaker.shared.AddUpdateReadDateWithoutNotificationToken(token: token)
            }
        }
    }
    
    func disableCurrentReadingStoryChangeFloatingButton() {
        guard let oldFloatingButton = self.currentReadStoryIDChangeAlertFloatingButton else { return }
        self.currentReadStoryIDChangeAlertFloatingButton = nil
        DispatchQueue.main.async {
            oldFloatingButton.hide()
        }
    }
    func currentReadingStoryIDChangedEventHandler(newReadingStoryID:String) {
        let currentStoryID = StorySpeaker.shared.storyID
        guard newReadingStoryID != currentStoryID else { return }
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: newReadingStoryID) else { return }
            let newChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: newReadingStoryID)
            DispatchQueue.main.async {
                self.currentReadStoryIDChangeAlertFloatingButton = FloatingButton.createNewFloatingButton()
                guard let floatingButton = self.currentReadStoryIDChangeAlertFloatingButton else { return }
                floatingButton.assignToView(view: self.view, currentOffset: CGPoint(x: -1, y: -1), text: String(format: NSLocalizedString("SpeechViewController_CurrentReadingStoryChangedFloatingButton_Format", comment: "他端末で更新された %d章 へ移動"), newChapterNumber), animated: true, bottomConstraintAppend: -32.0) {
                    StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: false)
                    floatingButton.hideAnimate()
                }
            }
        }
    }

    //MARK: 上のボタン群の設定
    var startStopButton:UIButton? = nil
    var shareButtonItem:UIBarButtonItem? = nil
    var skipBackwardButtonItem:UIButton? = nil
    var skipForwardButtonItem:UIButton? = nil
    // 右上のボタン群と画面下部のボタン群の両方で使う、設定配列から実際のボタンを作る処理。
    func createSpeechViewButtonArray(novelID: String, novelType: NovelType, aliveButtonSettings:[SpeechViewButtonSetting], buttonSize:CGFloat, isForBottomBar:Bool) -> [UIButton] {
        var barButtonArray:[UIButton] = []
        
        func createBarButtonItem(image: UIImage?, action: Selector, accessibilityLabel: String) -> UIButton {
            let button = UIButton(type: .system)
            button.setImage(image, for: .normal)
            button.addTarget(self, action: action, for: .touchUpInside)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.accessibilityLabel = accessibilityLabel
            let widthConstraint = button.widthAnchor.constraint(equalToConstant: buttonSize)
            widthConstraint.priority = UILayoutPriority(999) // 1000未満にする
            let heightConstraint = button.heightAnchor.constraint(equalToConstant: buttonSize)
            heightConstraint.priority = UILayoutPriority(999)
            NSLayoutConstraint.activate([
                widthConstraint,
                heightConstraint
            ])
            return button
        }

        for buttonSetting in aliveButtonSettings {
            if buttonSetting.isOn == false { continue }
            switch buttonSetting.type {
            case .openCurrentWebPage:
                if novelType == .URL {
                    let button = createBarButtonItem(
                        image: UIImage(systemName: "globe.americas.fill"),
                        action: #selector(self.openCurrentWebPageButtonClicked(_:)),
                        accessibilityLabel: NSLocalizedString("SpeechViewController_CurrentWebPageButton_VoiceOverTitle", comment: "現在のページをWeb取込タブで開く")
                    )
                    barButtonArray.append(button)
                }
            case .openWebPage:
                if novelType == .URL {
                    let button = createBarButtonItem(
                        image: UIImage(systemName: "globe.badge.chevron.backward"),
                        action: #selector(self.safariButtonClicked(_:)),
                        accessibilityLabel: NSLocalizedString("SpeechViewController_WebPageButton_VoiceOverTitle", comment: "Web取込タブで開く")
                    )
                    barButtonArray.append(button)
                }
            case .reload:
                if novelType == .URL || (novelType == .UserCreated && NovelSpeakerUtility.IsRegisteredOuterNovel(novelID: novelID)) {
                    let button = createBarButtonItem(
                        image: UIImage(systemName: "arrow.clockwise"),
                        action: #selector(self.urlRefreshButtonClicked(_:)),
                        accessibilityLabel: NSLocalizedString("SpeechViewController_RefreshButton_AccessibilityLabel", comment: "この小説の更新確認を行う")
                    )
                    barButtonArray.append(button)
                }
            case .share:
                if novelType == .URL {
                    let button = createBarButtonItem(
                        image: UIImage(systemName: "square.and.arrow.up"),
                        action: #selector(self.shareButtonClicked(_:)),
                        accessibilityLabel: NSLocalizedString("SpeechViewButtonType_Share", comment: "小説のURLをシェアする")
                    )
                    barButtonArray.append(button)
                }
            case .search:
                //barButtonArray.append(UIBarButtonItem(barButtonSystemItem: .search, target: self, action: #selector(searchButtonClicked(_:))))
                let button = createBarButtonItem(
                    image: UIImage(systemName: "magnifyingglass"),
                    action: #selector(self.searchButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_SearchButton_AccessibilityLabel", comment: "検索")
                )
                barButtonArray.append(button)
            case .searchByText:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "doc.text.magnifyingglass"),
                    action: #selector(self.searchByTextButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_SearchByTextButton_AccessibilityLabel", comment: "ページ内を検索")
                )
                button.accessibilityIdentifier = isForBottomBar ? "PageSearchBottomToggle" : "PageSearchToggle"
                barButtonArray.append(button)
            case .edit:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "pencil"),
                    action: #selector(self.editButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_Edit", comment: "編集")
                )
                barButtonArray.append(button)
            case .detail:
                let button = createBarButtonItem(
                    image: NovelSpeakerUtility.speechViewButtonImage(.detail),
                    action: #selector(self.detailButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_Detail", comment: "詳細")
                )
                barButtonArray.append(button)
            case .backup:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "tray.and.arrow.up"),
                    action: #selector(self.backupButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_BackupButton", comment: "バックアップ")
                )
                barButtonArray.append(button)
            case .skipBackward:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "gobackward.30"),
                    action: #selector(self.skipBackwardButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_SkipBackwardButtonTitle", comment: "巻き戻し")
                )
                button.accessibilityIdentifier = "ReaderSkipBackward"
                if isForBottomBar { self.bottomSkipBackwardButton = button } else { self.skipBackwardButtonItem = button }
                barButtonArray.append(button)
            case .skipForward:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "goforward.30"),
                    action: #selector(self.skipForwardButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_SkipForwardButtonTitle", comment: "少し先へ")
                )
                button.accessibilityIdentifier = "ReaderSkipForward"
                if isForBottomBar { self.bottomSkipForwardButton = button } else { self.skipForwardButtonItem = button }
                barButtonArray.append(button)
            case .showTableOfContents:
                let button = createBarButtonItem(
                    image: UIImage(systemName: "list.bullet"),
                    action: #selector(self.showTableOfContentsButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewController_ShowTableOfContentsButtonTitle", comment: "目次")
                )
                barButtonArray.append(button)
            case .addPageToOtherNovel:
                let button = createBarButtonItem(
                    image: NovelSpeakerUtility.speechViewButtonImage(.addPageToOtherNovel),
                    action: #selector(self.addPageToOtherNovelButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewButtonType_AddPageToOtherNovel", comment: "他の小説にこのページを追加する")
                )
                barButtonArray.append(button)
            case .audioCacheColors:
                guard offersAudioColors else { continue }
                let button = createBarButtonItem(image: nil, action: #selector(toggleAudioColors),
                    accessibilityLabel: NSLocalizedString("ReaderAudioColors_Toggle", comment: ""))
                button.accessibilityIdentifier = isForBottomBar ? "ReaderAudioColorsBottomToggle" : "ReaderAudioColorsToggle"
                button.accessibilityHint = NSLocalizedString("ReaderAudioColors_Legend", comment: "")
                updateAudioColorButton(button)
                barButtonArray.append(button)
            case .manualDialogue:
                let button = createBarButtonItem(
                    image: NovelSpeakerUtility.speechViewButtonImage(.manualDialogue),
                    action: #selector(self.openManualDialogue),
                    accessibilityLabel: NSLocalizedString("SpeechViewButtonType_ManualDialogue", comment: "セリフに話者を割り当てる")
                )
                button.accessibilityIdentifier = "ManualDialogueReaderEntry"
                barButtonArray.append(button)
            case .voicevoxCacheGeneration:
                guard StorefrontFeaturePolicy.allowsOptionalFeatures else { continue }
                let button = createBarButtonItem(
                    image: UIImage(systemName: VoicevoxCacheGenerator.shared.runningNovelID == novelID ? "v.circle.fill" : "v.circle"),
                    action: #selector(self.voicevoxCacheGenerationButtonClicked(_:)),
                    accessibilityLabel: NSLocalizedString("SpeechViewButtonType_VoicevoxCacheGeneration", comment: "事前生成音声を作る")
                )
                button.accessibilityIdentifier = isForBottomBar ? "ReaderGenerationBottom" : "ReaderGenerationUpper"
                if isForBottomBar { self.bottomVoicevoxCacheGenerationButtonItem = button }
                else { self.voicevoxCacheGenerationButtonItem = button }
                barButtonArray.append(button)
            case .speechStop:
                let playing = StorySpeaker.shared.isPlayng
                let button = createBarButtonItem(image: UIImage(systemName: playing ? "pause.fill" : "play.fill"), action: #selector(self.startStopButtonClicked(_:)), accessibilityLabel: NSLocalizedString(playing ? "SpeechViewController_Stop" : "SpeechViewController_Speak", comment: ""))
                if isForBottomBar { self.bottomStartStopButton = button } else { self.startStopButton = button }
                barButtonArray.append(button)
            default:
                break
            }
        }

        return barButtonArray
    }

    func assignUpperButtons(novelID: String, novelType: NovelType, aliveButtonSettings: [SpeechViewButtonSetting]) {
        DispatchQueue.main.async {
            self.upperButtonBar.update(on: self, retry: { [weak self] in self?.forceUpdateUpperButtons() },
                                       refresh: self.syncReaderPlaybackControls) {
                let mounted = (self.skipBackwardButtonItem, self.skipForwardButtonItem,
                               self.startStopButton, self.voicevoxCacheGenerationButtonItem)
                (self.skipBackwardButtonItem, self.skipForwardButtonItem,
                 self.startStopButton, self.voicevoxCacheGenerationButtonItem) = (nil, nil, nil, nil)
                let buttons = self.createSpeechViewButtonArray(novelID: novelID, novelType: novelType,
                                                               aliveButtonSettings: aliveButtonSettings,
                                                               buttonSize: 28, isForBottomBar: false)
                let candidate = (self.skipBackwardButtonItem, self.skipForwardButtonItem,
                                 self.startStopButton, self.voicevoxCacheGenerationButtonItem)
                // Do not point playback updates at candidates unless we install the new bar.
                (self.skipBackwardButtonItem, self.skipForwardButtonItem,
                 self.startStopButton, self.voicevoxCacheGenerationButtonItem) = mounted
                return (buttons, candidate.2, {
                    (self.skipBackwardButtonItem, self.skipForwardButtonItem,
                     self.startStopButton, self.voicevoxCacheGenerationButtonItem) = candidate
                })
            }
        }
    }

    //MARK: @objc Delegate methods
    @objc func voicevoxCacheGenerationButtonClicked(_ sender: Any) {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        let storyID = targetStoryID ?? StorySpeaker.shared.storyID
        guard !storyID.isEmpty else { return }
        VoicevoxCacheGenerationDialog.present(on: self, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))
    }

    @objc func backupButtonClicked(_ sender: UIBarButtonItem) {
        let storyID = StorySpeaker.shared.storyID
        guard storyID.count > 0 else { return }
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        NovelSpeakerUtility.CreateNovelOnlyBackup(novelIDArray: [novelID], viewController: self) { (fileUrl, fileName) in
            DispatchQueue.main.async {
                let activityViewController = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
                let frame = self.view.bounds
                activityViewController.popoverPresentationController?.sourceView = self.view
                activityViewController.popoverPresentationController?.sourceRect = CGRect(x: frame.width / 2 - 60, y: frame.size.height - 50, width: 120, height: 50)
                self.present(activityViewController, animated: true, completion: nil)
            }
        }
    }
    @objc func editButtonClicked(_ sender: UIBarButtonItem) {
        performSegue(withIdentifier: "WebViewToEditUserTextSegue", sender: self)
    }
    @objc func detailButtonClicked(_ sender: UIBarButtonItem) {
        performSegue(withIdentifier: "WebViewReaderToNovelDetailViewPushSegue", sender: self)
    }
    @objc func searchButtonClicked(_ sender: UIBarButtonItem) {
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true)
            func searchFunc(searchString:String?){
                NiftyUtility.EasyDialogNoButton(
                    viewController: self,
                    title: NSLocalizedString("SpeechViewController_NowSearchingTitle", comment: "検索中"),
                    message: nil) { (searchingDialog) in
                    RealmUtil.RealmBlock { (realm) -> Void in
                        var displayTextArray:[String] = []
                        let storyID = StorySpeaker.shared.storyID
                        RealmStoryBulk.SearchAllStoryFor(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID)) { (story) -> Bool in
                            guard let searchString = searchString else { return true }
                            if searchString.count <= 0 { return true }
                            return story.content.contains(searchString)
                        } iterate: { (story) in
                            displayTextArray.append("\(story.chapterNumber): \(story.GetSubtitle())")
                        }
                        var selectedText:String? = nil
                        if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID) {
                            selectedText = "\(story.chapterNumber): " + story.GetSubtitle()
                        }
                        let picker = PickerViewDialog.createNewDialog(displayTextArray: displayTextArray, firstSelectedString: selectedText) { (selectedText) in
                            guard let number = selectedText.components(separatedBy: ":").first, let chapterNumber = Int(number), let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: RealmStoryBulk.CreateUniqueID(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID), chapterNumber: chapterNumber)) else { return }
                            StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true)
                        }
                        searchingDialog.dismiss(animated: false) {
                            picker?.popup(completion: nil)
                        }
                    }
                }
            }
            
            NiftyUtility.EasyDialogTextInput2Button(
                viewController: self,
                title: NSLocalizedString("SpeechViewController_SearchDialogTitle", comment: "検索"),
                message: NSLocalizedString("SpeechViewController_SearchDialogMessage", comment: "本文中から文字列を検索します"),
                textFieldText: nil,
                placeHolder: NSLocalizedString("SpeechViewController_SearchDialogPlaceholderText", comment: "空文字列で検索すると全ての章がリストされます"),
                leftButtonText: NSLocalizedString("Cancel_button", comment: "Cancel"),
                rightButtonText: NSLocalizedString("OK_button", comment: "OK"),
                leftButtonAction: nil,
                rightButtonAction: { (filterText) in
                    NovelSpeakerUtility.SearchStoryFor(selectedStoryID: StorySpeaker.shared.storyID, viewController: self, searchString: filterText) { (story) in
                        StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true)
                    }
                },
                shouldReturnIsRightButtonClicked: true,
                completion: nil)
        }
    }

    func clearSearchView() {
        searchTextCache = searchView?.searchTextField.text ?? searchTextCache
        pageSearchSerial &+= 1
        let session = pageSearchSession
        pageSearchSession = nil; pageSearchBegan = false
        searchView?.searchTextField.resignFirstResponder()
        searchView?.removeFromSuperview(); searchView = nil
        if let session { webSpeechTool.pageSearch("end", session: session) }
    }

    private func beginPageSearchIfReady() {
        guard !pageSearchBegan, let session = pageSearchSession, webSpeechTool.isPageSearchReady else { return }
        pageSearchBegan = true
        webSpeechTool.pageSearch("begin", session: session)
    }

    func searchResultAnnounceIfVoiceOverEnabled(foundString:String){
        guard UIAccessibility.isVoiceOverRunning == true else { return }
        let announceString = String(format: NSLocalizedString("SpeechViewController_SearchByText_Found_Announce_to_VoiceOverUser_Formated", comment: "%@"), foundString)
        StorySpeaker.shared.AnnounceSpeech(text: announceString)
    }
    
    func prevSearchByText(searchString: String) { searchPage(searchString, direction: -1) }
    func nextSearchByText(searchString: String) { searchPage(searchString, direction: 1) }

    private func searchPage(_ query: String, direction: Int) {
        guard let session = pageSearchSession, let panel = searchView else { return }
        searchTextCache = query; pageSearchSerial &+= 1
        let serial = pageSearchSerial
        beginPageSearchIfReady()
        webSpeechTool.pageSearch("search", session: session, query: query, direction: direction) { [weak self, weak panel] result in
            guard let self, let panel, self.pageSearchSession == session,
                  self.pageSearchSerial == serial, self.searchView === panel else { return }
            guard let result else {
                panel.setResultStatus(NSLocalizedString("PageSearch_NotReady", comment: "")); return
            }
            if query.isEmpty { panel.setResultStatus(nil); return }
            var status = String(format: NSLocalizedString("PageSearch_ResultCount", comment: ""), result.position, result.count)
            if result.count == 0 || result.edge { status += "\n" + NSLocalizedString("SpeechViewController_SearchByText_NotFound", comment: "") }
            panel.setResultStatus(status)
            if result.position > 0 && !result.edge { self.searchResultAnnounceIfVoiceOverEnabled(foundString: query) }
        }
    }

    @objc func searchByTextButtonClicked(_ sender: UIBarButtonItem) {
        if searchView != nil { clearSearchView(); return }
        if StorySpeaker.shared.isPlayng {
            RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
        }
        pageSearchSession = UUID().uuidString; pageSearchBegan = false
        beginPageSearchIfReady()
        let parentView = parent?.parent?.view ?? navigationController?.view ?? view!
        searchView = SearchFloatingView.generate(parentView: parentView, firstText: searchTextCache,
            leftButtonClickHandler: { [weak self] query in self?.prevSearchByText(searchString: query ?? "") },
            rightButtonClickHandler: { [weak self] query in self?.nextSearchByText(searchString: query ?? "") },
            isDeletedHandler: { [weak self] in self?.clearSearchView() })
        searchView?.searchTextDidChangeHandler = { [weak self] in
            guard let self, let session = self.pageSearchSession else { return }
            self.pageSearchSerial &+= 1
            self.webSpeechTool.pageSearch("clear", session: session)
            self.searchView?.setResultStatus(nil)
        }
    }

    @objc func shareButtonClicked(_ sender: UIBarButtonItem) {
        let storyID = StorySpeaker.shared.storyID
        NovelSpeakerUtility.ShareStory(viewController: self, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID), barButton: self.shareButtonItem)
    }
    
    @objc func urlRefreshButtonClicked(_ sender: UIBarButtonItem) {
        let storyID = StorySpeaker.shared.storyID
        NovelDownloadQueue.shared.addQueue(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))
    }
    @objc func openCurrentWebPageButtonClicked(_ sender: UIBarButtonItem) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let urlString = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: StorySpeaker.shared.storyID)?.url, let url = URL(string: urlString) else {
                return
            }
            BookShelfTreeViewController.LoadWebPageOnWebImportTab(url: url)
        }
    }
    @objc func safariButtonClicked(_ sender: UIBarButtonItem) {
        RealmUtil.RealmBlock { (realm) -> Void in
            let storyID = StorySpeaker.shared.storyID
            guard storyID.count > 0, let urlString = RealmNovel.SearchNovelWith(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID))?.url, let url = URL(string: urlString) else {
                return
            }
            BookShelfTreeViewController.LoadWebPageOnWebImportTab(url: url)
        }
    }
    
    func CheckFolderAndStartSpeech() {
        RealmUtil.RealmBlock { realm in
            self.disableCurrentReadingStoryChangeFloatingButton()
            self.webSpeechTool.getSelectedLocation { location in
                print("startStopButtonClicked selectedLocation: \(location ?? -1)")
                RealmUtil.RealmBlock { realm in
                    if let location = location {
                        StorySpeaker.shared.setReadLocationWith(realm: realm, location: location)
                    }
                    func runNextSpeech(nextFolder:RealmNovelTag?){
                        StorySpeaker.shared.targetFolderNameForGoToNextSelectedFolderdNovel = nextFolder?.name
                        self.clearSearchView()
                        RealmUtil.RealmBlock { realm in
                            StorySpeaker.shared.StartSpeech(realm: realm, withMaxSpeechTimeReset: true, callerInfo: "小説本文画面(Speakボタンを押した 又は 本棚画面で「▶︎ 再生:〜」を選択した 又は 次のフォルダの小説に移行した).\(#function)", isNeedRepeatSpeech: true)
                            self.checkDummySpeechFinished()
                        }
                    }
                    let storyID = StorySpeaker.shared.storyID
                    if let repeatType = RealmGlobalState.GetInstanceWith(realm: realm)?.repeatSpeechType, repeatType == .GoToNextSelectedFolderdNovel, let folderArray = RealmNovelTag.SearchWith(realm: realm, novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID), type: RealmNovelTag.TagType.Folder) {
                        let folderArray = Array(folderArray)
                        if folderArray.count == 1, let folder = folderArray.first {
                            runNextSpeech(nextFolder: folder)
                            return
                        }else if folderArray.count > 1 {
                            EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: { vc in
                                let section = Section(NSLocalizedString("SpeechViewController_SelectFolder_Title", comment: "連続再生するフォルダを選択"))
                                for folder in folderArray {
                                    section <<< LabelRow() {
                                        $0.title = folder.name
                                        $0.cell.textLabel?.numberOfLines = 0
                                        $0.cell.accessibilityTraits = .button
                                    }.onCellSelection({ (_, row) in
                                        runNextSpeech(nextFolder: folder)
                                        vc.close(animated: true, completion: nil)
                                    })
                                }
                                vc.form +++ section
                                vc.form +++ Section()
                                <<< LabelRow() {
                                    $0.title = NSLocalizedString("SpeechViewController_NotUseNextSpeechNovel", comment: "続けて再生を使わずに開始")
                                    $0.cell.textLabel?.numberOfLines = 0
                                    $0.cell.accessibilityTraits = .button
                                }.onCellSelection({ (_, row) in
                                    runNextSpeech(nextFolder: nil)
                                    vc.close(animated: true, completion: nil)
                                })
                                <<< LabelRow() {
                                    $0.title = NSLocalizedString("Cancel", comment: "Cancel")
                                    $0.cell.textLabel?.numberOfLines = 0
                                    $0.cell.accessibilityTraits = .button
                                }.onCellSelection({ (_, row) in
                                    vc.close(animated: true, completion: nil)
                                })
                            }, parentViewController: self, animated: true, completion: nil)
                            return
                        }
                    }
                    runNextSpeech(nextFolder: nil)
                }
            }
        }
    }

    @objc func startStopButtonClicked(_ sender: UIBarButtonItem) {
        RealmUtil.RealmBlock { (realm) -> Void in
            if StorySpeaker.shared.isPlayng {
                StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true)
            }else{
                self.CheckFolderAndStartSpeech()
            }
        }
    }
    @objc func skipBackwardButtonClicked(_ sender: UIBarButtonItem) {
        skipDuringSpeech(forward: false)
    }
    @objc func skipForwardButtonClicked(_ sender: UIBarButtonItem) {
        skipDuringSpeech(forward: true)
    }

    private func skipDuringSpeech(forward: Bool) {
        NiftyUtility.DispatchSyncMainQueue {
            let speaker = StorySpeaker.shared
            guard speaker.isPlayng else { return }
            RealmUtil.RealmBlock { realm in
                speaker.StopSpeech(realm: realm, stopAudioSession: false) { [weak self] in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        // チャプターをまたぐ場合、完了は SetStoryAsync のバックグラウンドキューから来る。
                        let resume: () -> Void = { [weak self] in
                            DispatchQueue.main.async {
                                guard let self else { return }
                                self.clearSearchView()
                                RealmUtil.RealmBlock { realm in
                                    speaker.StartSpeech(realm: realm, withMaxSpeechTimeReset: true,
                                                        callerInfo: forward ? "小説本文画面(少し進めるボタン)" : "小説本文画面(少し戻すボタン)",
                                                        isNeedRepeatSpeech: true)
                                }
                            }
                        }
                        RealmUtil.RealmBlock { realm in
                            if forward { speaker.SkipForward(realm: realm, length: 30, completion: resume) }
                            else { speaker.SkipBackward(realm: realm, length: 30, completion: resume) }
                        }
                    }
                }
            }
        }
    }
    @objc func showTableOfContentsButtonClicked(_ sender: UIBarButtonItem) {
        NovelSpeakerUtility.SearchStoryFor(selectedStoryID: StorySpeaker.shared.storyID, viewController: self, searchString: nil) { (story) in
            StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true)
        }
    }

    // 「他の小説にこのページを追加する」。通常の本文画面(SpeechViewController)と同一実装。
    @objc func addPageToOtherNovelButtonClicked(_ sender: Any) {
        let storyID = StorySpeaker.shared.storyID
        let currentNovelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
        let story:Story? = RealmUtil.RealmBlock { (realm) -> Story? in
            return RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID)
        }
        guard let story = story else { return }
        let content = story.content
        let subtitle = story.subtitle
        MultipleNovelIDSelectorViewController.PushSingleSelector(
            parent: self,
            excludeNovelID: currentNovelID,
            title: NSLocalizedString("SpeechViewButtonType_AddPageToOtherNovel", comment: "他の小説にこのページを追加する"),
            confirmMessage: { novelTitle in
                String(format: NSLocalizedString("AddPageToOtherNovel_ConfirmMessage", comment: "「%@」にこのページを追加しますか？"), novelTitle)
            },
            onConfirmed: { [weak self] targetNovelID in
                guard let self = self else { return }
                let result = NovelSpeakerUtility.AppendPageToNovelTail(targetNovelID: targetNovelID, content: content, subtitle: subtitle)
                let message = result ? NSLocalizedString("AddPageToOtherNovel_Success", comment: "ページを追加しました。") : NSLocalizedString("AddPageToOtherNovel_Failure", comment: "ページの追加に失敗しました。")
                NiftyUtility.EasyDialogMessageDialog(viewController: self, message: message)
            })
    }

    @objc func chapterSliderValueChanged(_ sender: Any) {
        disableCurrentReadingStoryChangeFloatingButton()
        let storyID = StorySpeaker.shared.storyID
        let chapterNumber = Int(self.chapterSlider.value + 0.5)
        let targetStoryID = RealmStoryBulk.CreateUniqueID(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: storyID), chapterNumber: chapterNumber)
        //self.chapterSlider.value = Float(chapterNumber)
        RealmUtil.RealmBlock { (realm) -> Void in
            if let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: targetStoryID) {
                StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true)
            }
        }
    }
    
    @objc func previousChapterButtonClicked(_ sender: Any) {
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            StorySpeaker.shared.LoadPreviousChapter(realm: realm)
        }
    }
    @objc func nextChapterButtonClicked(_ sender: Any) {
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            StorySpeaker.shared.LoadNextChapter(realm: realm)
        }
    }

    
    func assignHideToToggleInterfaceButton() {
        guard let toggleInterfaceButton = self.toggleInterfaceButton else { return }
        toggleInterfaceButton.accessibilityLabel = NSLocalizedString("WebSpechViewController_ToggleInterfaceButton_Hide_Title", comment: "本文のみへ")
        DispatchQueue.main.async {
            if #available(iOS 13.0, *), let img = UIImage(systemName: "dock.arrow.down.rectangle", withConfiguration:  UIImage.SymbolConfiguration(pointSize: 24, weight: .light, scale: .default)) {
                toggleInterfaceButton.setImage(img, for: .normal)
            } else {
                toggleInterfaceButton.setTitle(NSLocalizedString("WebSpechViewController_ToggleInterfaceButton_Hide_Title", comment: "本文のみへ"), for: .normal)
                let (foregroundColor, backgroundColor) = self.getForegroundBackgroundColor()
                toggleInterfaceButton.backgroundColor = foregroundColor
                toggleInterfaceButton.setTitleColor(backgroundColor, for: .normal)
            }
        }
    }
    func assignDisplayToToggleInterfaceButton() {
        guard let toggleInterfaceButton = self.toggleInterfaceButton else { return }
        toggleInterfaceButton.accessibilityLabel = NSLocalizedString("WebSpechViewController_ToggleInterfaceButton_Display_Title", comment: "ボタン表示")
        DispatchQueue.main.async {
            if #available(iOS 13.0, *), let img = UIImage(systemName: "dock.arrow.up.rectangle", withConfiguration:  UIImage.SymbolConfiguration(pointSize: 24, weight: .light, scale: .default)) {
                toggleInterfaceButton.setImage(img, for: .normal)
            } else {
                toggleInterfaceButton.setTitle(NSLocalizedString("WebSpechViewController_ToggleInterfaceButton_Display_Title", comment: "ボタン表示"), for: .normal)
                let (foregroundColor, backgroundColor) = self.getForegroundBackgroundColor()
                toggleInterfaceButton.backgroundColor = foregroundColor
                toggleInterfaceButton.setTitleColor(backgroundColor, for: .normal)
            }
        }
    }

    @objc func toggleInterfaceButtonClicked(_ sender: UIButton) {
        guard !isTogglingReaderInterface, webSpeechTool.wkWebView != nil else { return }
        isTogglingReaderInterface = true
        let storyID = StorySpeaker.shared.storyID
        let vertical = currentViewTypeCache == .webViewVertical || currentViewTypeCache == .webViewVertical2Column
        webSpeechTool.getReaderVisibleAnchor(reuseSectionAnchor: true) { [weak self] anchor in
            guard let self else { return }
            func finish() { self.isTogglingReaderInterface = false }
            guard StorySpeaker.shared.storyID == storyID else { finish(); return }
            func toggle(currentLocation: Int?) {
                guard StorySpeaker.shared.storyID == storyID else { finish(); return }
                func restore() {
                    guard StorySpeaker.shared.storyID == storyID else { finish(); return }
                    RealmUtil.RealmBlock { realm in
                        guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: storyID) else { finish(); return }
                        let readLocation = story.readLocation(realm: realm)
                        self.webSpeechTool.highlightSpeechLocation(location: readLocation, length: 1, preserveSelection: anchor?.vertical == true) {
                            if let anchor {
                                self.webSpeechTool.restoreReaderVisibleAnchor(anchor, retainSectionAnchor: true) {
                                    finish()
                                }
                            } else {
                                let index = currentLocation ?? readLocation
                                self.webSpeechTool.scrollToIndex(location: index, length: 1, scrollRatio: 0.95) {
                                    finish()
                                }
                            }
                        }
                    }
                }
                if self.isReaderInterfaceHidden {
                    self.displayTopAndDownComponents(animated: false, animateCompletion: restore)
                } else {
                    self.hideTopAndDownComponents(animated: false, animateCompletion: restore)
                }
            }
            if anchor != nil {
                toggle(currentLocation: nil)
            } else {
                self.webSpeechTool.getCurrentDisplayLocation(xRatio: vertical ? 0.99 : 0.5, yRatio: vertical ? 0.5 : 0.03) { toggle(currentLocation: $0) }
            }
        }
    }

    @objc func leftSwipe(_ sender: UISwipeGestureRecognizer) {
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            StorySpeaker.shared.LoadNextChapter(realm: realm)
        }
    }
    @objc func rightSwipe(_ sender: UISwipeGestureRecognizer) {
        disableCurrentReadingStoryChangeFloatingButton()
        RealmUtil.RealmBlock { (realm) -> Void in
            StorySpeaker.shared.LoadPreviousChapter(realm: realm)
        }
    }

    
    private func updateReaderColorOptions() {
        audioColors.setOptions(audio: offersAudioColors && ReaderAudioColorPreference.enabled,
            replacements: WebSpeechViewTool.supportsAudioColors(currentViewTypeCache) && NovelSpeakerUtility.IsDisplaySpeechModChange())
    }

    @objc private func toggleAudioColors() {
        guard offersAudioColors else { return }
        ReaderAudioColorPreference.enabled.toggle()
        updateReaderColorOptions()
        syncAudioColorControls()
    }

    private func updateAudioColorButton(_ button: UIButton) {
        let enabled = ReaderAudioColorPreference.enabled
        button.setImage(UIImage(systemName: enabled ? "paintpalette.fill" : "paintpalette"), for: .normal)
        button.accessibilityValue = NSLocalizedString(enabled ? "ReaderAudioColors_On" : "ReaderAudioColors_Off", comment: "")
        button.accessibilityTraits = enabled ? [.button, .selected] : [.button]
    }

    private func syncAudioColorControls() {
        let enabled = ReaderAudioColorPreference.enabled
        func visit(_ view: UIView) {
            if let button = view as? UIButton {
                switch button.accessibilityIdentifier {
                case "ReaderAudioColorsToggle", "ReaderAudioColorsBottomToggle": updateAudioColorButton(button)
                default: break
                }
                if let menu = button.menu, menu.children.contains(where: { ($0 as? UIAction)?.identifier.rawValue == "reader.audioColors" }) {
                    button.menu = menu.replacingChildren(menu.children.map { entry in
                        guard let action = entry as? UIAction, action.identifier.rawValue == "reader.audioColors" else { return entry }
                        return UIAction(title: action.title, image: UIImage(systemName: enabled ? "paintpalette.fill" : "paintpalette"),
                                        identifier: action.identifier, state: enabled ? .on : .off) { [weak self] _ in self?.toggleAudioColors() }
                    })
                }
            }
            for child in view.subviews { visit(child) }
        }
        if let bar = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: navigationItem) { visit(bar) }
        if let bottomButtonBar {
            for button in bottomButtonBar.buttonsForStateUpdates { visit(button) }
            visit(bottomButtonBar)
        }
    }

    //MARK: StorySpeakerDeletgate handler

    func syncPreGeneratedAudioControls(generatingNovelID: String?) {
        let novelID = RealmStoryBulk.StoryIDToNovelID(storyID: self.targetStoryID ?? StorySpeaker.shared.storyID)
        let active = !novelID.isEmpty && generatingNovelID == novelID
        let image = UIImage(systemName: active ? "v.circle.fill" : "v.circle")
        func update(_ view: UIView) {
            if let button = view as? UIButton {
                if button.accessibilityIdentifier == "ReaderGenerationUpper" || button.accessibilityIdentifier == "ReaderGenerationBottom" {
                    button.setImage(image, for: .normal)
                    button.accessibilityTraits = active ? [.button, .selected] : [.button]
                }
                if let menu = button.menu {
                    button.menu = menu.replacingChildren(menu.children.map { item in
                        guard let action = item as? UIAction, action.identifier.rawValue == "reader.generation" else { return item }
                        return UIAction(title: action.title, image: image, identifier: action.identifier, attributes: action.attributes, state: active ? .on : .off) { [weak self] _ in
                            self?.voicevoxCacheGenerationButtonClicked(button)
                        }
                    })
                }
            }
            for child in view.subviews { update(child) }
        }
        for button in [voicevoxCacheGenerationButtonItem, bottomVoicevoxCacheGenerationButtonItem].compactMap({ $0 }) { update(button) }
        if let root = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: navigationItem) { update(root) }
        if let bottomButtonBar { update(bottomButtonBar); for button in bottomButtonBar.buttonsForStateUpdates { update(button) } }
    }

    func syncReaderPlaybackControls() {
        DispatchQueue.main.async { [weak self] in
            self?.applyReaderPlaybackControls(playing: StorySpeaker.shared.isPlayng)
        }
    }

    func applyReaderPlaybackControls(playing: Bool) {
        self.syncPreGeneratedAudioControls(generatingNovelID: VoicevoxCacheGenerator.shared.runningNovelID)
        for button in [self.startStopButton, self.bottomStartStopButton] {
            button?.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill"), for: .normal)
            button?.accessibilityLabel = NSLocalizedString(playing ? "SpeechViewController_Stop" : "SpeechViewController_Speak", comment: "")
        }
        // Overflow actions snapshot the image/title, so refresh that snapshot too.
        if let root = NovelSpeakerUtility.UpperButtonBarLayout.rightBarCustomView(for: self.navigationItem) {
            func refreshMenu(_ view: UIView) {
                if let button = view as? UIButton, let menu = button.menu {
                    let children = menu.children.map { element -> UIMenuElement in
                        guard let action = element as? UIAction else { return element }
                        if ["ReaderSkipBackward", "ReaderSkipForward"].contains(action.identifier.rawValue) {
                            action.attributes = playing ? [] : [.disabled]
                            return action
                        }
                        guard action.identifier.rawValue == "reader.playback", let playback = self.startStopButton else { return element }
                        return UIAction(title: playback.accessibilityLabel ?? "", image: playback.image(for: .normal), identifier: action.identifier) { [weak playback] _ in playback?.sendActions(for: .touchUpInside) }
                    }
                    button.menu = menu.replacingChildren(children)
                }
                for child in view.subviews { refreshMenu(child) }
            }
            refreshMenu(root)
        }
        self.skipBackwardButtonItem?.isEnabled = playing
        self.skipForwardButtonItem?.isEnabled = playing
        self.bottomSkipBackwardButton?.isEnabled = playing
        self.bottomSkipForwardButton?.isEnabled = playing
        self.bottomButtonBar?.refreshStateMenus()
        self.syncAudioColorControls()
        if playing { self.removeCustomUIMenu() } else { self.setCustomUIMenu() }
    }
    func storySpeakerStartSpeechEvent(storyID:String) { syncReaderPlaybackControls() }
    func storySpeakerStopSpeechEvent(storyID:String) { syncReaderPlaybackControls() }
    func storySpeakerUpdateReadingPoint(storyID:String, range:NSRange) {
        // 音声エンジンや章移動からはメイン以外で通知される。UIの状態確認ごとメインへ移す。
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.storySpeakerUpdateReadingPoint(storyID: storyID, range: range) }
            return
        }
        guard pageSearchSession == nil, StorySpeaker.shared.storyID == storyID, webSpeechTool.isPageSearchReady else { return }
        let location:Int
        if self.isNeedCollectDisplayLocation, let webViewWholeText = self.webViewDisplayWholeText, let speakerWholeText = self.speakerDisplayWholeText, webViewWholeText.count != speakerWholeText.count, speakerWholeText.count > 0 {
            location = Int(Double(webViewWholeText.count) * Double(range.location) / Double(speakerWholeText.count))
        }else{
            location = range.location
        }
        // 自分でスクロールした直後はスクロールだけ止める。
        // ハイライト(canvas)はそのまま動かして構わない(スクロールしないので支障がない)。
        // ただし selection の張り替えは JS 側(SetKeepUserSelection)で止めてある。
        if self.isScrollFollowSuspended {
            self.scrollFollowPendingLocation = location
            self.webSpeechTool.highlightSpeechLocation(location: location, length: range.length, completionHandler: nil)
            return
        }
        let document = webSpeechTool.pageSearchDocumentGeneration
        webSpeechTool.highlightSpeechLocation(location: location, length: range.length) { [weak self] in
            guard let self, self.webSpeechTool.pageSearchDocumentGeneration == document,
                  StorySpeaker.shared.storyID == storyID, self.pageSearchSession == nil, !self.isScrollFollowSuspended else { return }
            self.webSpeechTool.scrollToIndex(location: location, length: 1, scrollRatio: 0.3, followingSpeech: true)
        }
    }
    func storySpeakerStoryChanged(story:Story) {
        self.readingChapterStoryUpdateDate = Date()
        // ページが変わると表示位置も溜めていた発話位置も意味を失うので一時停止は取り消す。
        NiftyUtility.DispatchSyncMainQueue {
            self.cancelScrollFollowSuspend()
        }
        self.speakerDisplayWholeText = StorySpeaker.shared.GenerateWholeDisplayText()
        self.loadStoryWithoutStorySpeakerWith(story: story)
        DispatchQueue.main.async {
            self.observeStory(storyID: story.storyID)
            self.observeNovel(novelID: RealmStoryBulk.StoryIDToNovelID(storyID: story.storyID))
        }
        self.applyChapterListChange()
        if self.isNeedResumeSpeech {
            self.isNeedResumeSpeech = false
            DispatchQueue.main.async {
                self.CheckFolderAndStartSpeech()
            }
        }
    }
}

// MARK: 発話位置への自動スクロールの一時停止
extension WebSpeechViewController {
    // 設定されている「手動スクロールで止める秒数」。0 ならこの機能自体を使わない。
    func scrollFollowSuspendSecond() -> Int {
        return RealmUtil.RealmBlock { (realm) -> Int in
            return RealmGlobalState.GetInstanceWith(realm: realm)?.scrollFollowSuspendSecond ?? 0
        }
    }

    // second 秒だけ自動スクロールを止める。既に止まっていれば測り直す。
    func suspendScrollFollow(second:Int) {
        if second <= 0 { return }
        self.scrollFollowSuspendTimer?.invalidate()
        self.scrollFollowSuspendTimer = nil
        self.isScrollFollowSuspended = true
        self.scrollFollowSuspendTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(second), repeats: false) { [weak self] _ in
            self?.resumeScrollFollow()
        }
    }

    // 一時停止を取り消す(溜めていた発話位置へは追いつかない)。
    func cancelScrollFollowSuspend() {
        self.scrollFollowSuspendTimer?.invalidate()
        self.scrollFollowSuspendTimer = nil
        self.scrollFollowPendingLocation = nil
        self.isScrollFollowSuspended = false
    }

    // 自動スクロールを再開する。止まっている間に発話が進んでいれば、その位置へ追いつく。
    func resumeScrollFollow() {
        self.scrollFollowSuspendTimer?.invalidate()
        self.scrollFollowSuspendTimer = nil
        if self.isScrollFollowSuspended == false { return }
        self.isScrollFollowSuspended = false
        guard let location = self.scrollFollowPendingLocation else { return }
        self.scrollFollowPendingLocation = nil
        self.webSpeechTool.highlightSpeechLocation(location: location, length: 1) {
            self.webSpeechTool.scrollToIndex(location: location, length: 1, scrollRatio: 0.3, followingSpeech: true)
        }
    }

    // 長押しは OS 標準の選択用ジェスチャと同時に動いてもらう必要がある。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return gestureRecognizer === self.speakFromHereLongPressRecognizer
    }

    @objc func handleSpeakFromHereLongPress(_ gestureRecognizer: UILongPressGestureRecognizer) {
        guard gestureRecognizer.state == .began, StorySpeaker.shared.isPlayng else { return }
        // viewDidLoad で設定した UIMenuController.shared.menuItems が長押しの時点では
        // 空になっている事があるので貼り直す(通常版と同じ理由)。
        self.setCustomUIMenu()
        // 一時停止していないと、選んだ位置が次の発話位置更新で上書きされてしまうので、
        // 長押しの開始時点で一時停止を始める(秒数は手動スクロール時と同じ設定値を使う)。
        self.suspendScrollFollow(second: self.scrollFollowSuspendSecond())
    }

    // 発話を止めずに、選択されている位置へ読み上げ位置だけを移す。
    @objc func speakFromHere(sender: UIMenuItem) {
        self.webSpeechTool.getSelectedLocation { location in
            guard let location = location, location >= 0 else { return }
            NiftyUtility.DispatchSyncMainQueue {
                RealmUtil.RealmBlock { (realm) -> Void in
                    StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: false) {
                        RealmUtil.RealmBlock { (realm) -> Void in
                            StorySpeaker.shared.setReadLocationWith(realm: realm, location: location)
                        }
                        self.clearSearchView()
                        // 連打で AVSpeechSynthesizer が固着するのを避けるため、再生再開はデバウンス経由で行う。
                        StorySpeaker.shared.scheduleSpeechRestartAfterSeek(callerInfo: "小説本文画面(WebView)の長押しメニューの「ここから発話開始」.\(#function)")
                    }
                }
            }
            // 移動先へすぐ追従してほしいので、一時停止は解除する。
            DispatchQueue.main.async {
                self.cancelScrollFollowSuspend()
            }
        }
    }
}

// MARK: custom UI Menu 周り
extension WebSpeechViewController {
    func setCustomUIMenu() {
        let menuController = UIMenuController.shared
        let speechModMenuItem = UIMenuItem.init(title: NSLocalizedString("SpeechViewController_AddSpeechModSettings", comment: "読み替え辞書へ登録"), action: #selector(setSpeechModSetting(sender:)))
        let speechModForThisNovelMenuItem = UIMenuItem.init(title: NSLocalizedString("SpeechViewController_AddSpeechModSettingsForThisNovel", comment: "この小説用の読み替え辞書へ登録"), action: #selector(setSpeechModForThisNovelSetting(sender:)))
        let checkSpeechTextMenuItem = UIMenuItem.init(title: NSLocalizedString("SpeechViewController_AddCheckSpeechText", comment: "読み替え後の文字列を確認する"), action: #selector(checkSpeechText(sender:)))
        // 「全てを選択する」は常にメニュー項目として登録し、表示可否は canPerformAction で(長押しメニュー削減設定に従って)判定する。
        let selectAllMenuItem = UIMenuItem.init(title: NSLocalizedString("SpeechViewController_SelectAllText", comment: "全てを選択する"), action: #selector(selectAllText(sender:)))
        // 「ここから発話開始」は常に登録しておいて、表示可否は canPerformAction に任せる
        // (発話中 かつ 自動スクロール一時停止中 の時だけ表示される)。
        let speakFromHereMenuItem = UIMenuItem.init(title: NSLocalizedString("SpeechViewController_SpeakFromHere", comment: "ここから発話開始"), action: #selector(speakFromHere(sender:)))
        let menuItems:[UIMenuItem] = [speechModMenuItem, speechModForThisNovelMenuItem, checkSpeechTextMenuItem, selectAllMenuItem, speakFromHereMenuItem]
        menuController.menuItems = menuItems
        #if targetEnvironment(macCatalyst)
        #if false
        let intraction = UIContextMenuInteraction(delegate: self)
        self.textWebView?.addInteraction(intraction)
        #endif
        #endif
    }
    func removeCustomUIMenu() {
        let menuController = UIMenuController.shared
        menuController.menuItems = []
    }
    
    @objc func setSpeechModSetting(sender: UIMenuItem){
        self.webSpeechTool.getSelectedString { string in
            guard let text = string, text.count > 0 else { return }
            DispatchQueue.main.async {
                let nextViewController = CreateSpeechModSettingViewControllerSwift()
                nextViewController.targetSpeechModSettingBeforeString = text
                nextViewController.targetNovelID = RealmSpeechModSetting.anyTarget
                nextViewController.isUseAnyNovelID = true
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }
        }
    }
    @objc func setSpeechModForThisNovelSetting(sender: UIMenuItem){
        self.webSpeechTool.getSelectedString { string in
            guard let text = string, text.count > 0 else { return }
            DispatchQueue.main.async {
                let nextViewController = CreateSpeechModSettingViewControllerSwift()
                nextViewController.targetSpeechModSettingBeforeString = text
                nextViewController.isUseAnyNovelID = true
                if let storyID = self.targetStoryID {
                    nextViewController.targetNovelID = RealmStoryBulk.StoryIDToNovelID(storyID: storyID)
                }else{
                    // 不測の事態だ……('A`)
                    return
                }
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }
        }
    }

    @objc func checkSpeechText(sender: UIMenuItem) {
        self.webSpeechTool.getSelectedRange { startIndex, endIndex in
            print("startIndex: \(String(describing: startIndex)), endIndex: \(String(describing: endIndex))")
            guard let startIndex = startIndex, let endIndex = endIndex, startIndex <= endIndex else { return }
            DispatchQueue.main.async {
                let speechText = StorySpeaker.shared.GenerateSpeechTextFrom(displayTextRange: NSMakeRange(startIndex, endIndex - startIndex))
                NiftyUtility.EasyDialogLongMessageDialog(viewController: self, message: speechText)
            }
        }
    }

    // WKWebView 上の本文を全選択する(標準の「すべてを選択」が出ないため独自に提供)。
    // プログラムによる選択では標準の編集メニュー(コピー等)が自動で出ないので、
    // 選択範囲の矩形を取得して自前で編集メニューを提示する。
    @objc func selectAllText(sender: UIMenuItem) {
        guard let webView = self.textWebView else { return }
        // 全選択し、選択範囲の矩形(getBoundingClientRect: ビューポート座標)を JSON で返す。
        let js = "(function(){var r=document.createRange();r.selectNodeContents(document.body);var s=window.getSelection();s.removeAllRanges();s.addRange(r);try{var rc=s.getRangeAt(0).getBoundingClientRect();return JSON.stringify({x:rc.left,y:rc.top,w:rc.width,h:rc.height});}catch(e){return \"\";}})()"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self else { return }
            guard let jsonString = result as? String,
                  let data = jsonString.data(using: .utf8),
                  let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Double],
                  let x = dict["x"], let y = dict["y"], let w = dict["w"], let h = dict["h"] else { return }
            // getBoundingClientRect はビューポート座標なので、そのまま WKWebView 自身の座標系として扱える(ズーム無し前提)。
            let rectInWebView = CGRect(x: x, y: y, width: w, height: h)
            DispatchQueue.main.async {
                self.presentEditMenu(webView: webView, rectInWebView: rectInWebView)
            }
        }
    }

    // 選択範囲の矩形に編集メニュー(コピー等)を提示する。
    // WKWebView の copy: を効かせるため、メニューは WKWebView に紐付けて(= WKWebView の
    // レスポンダ連鎖を辿らせて)提示する。iOS16+ は UIEditMenuInteraction、それ未満は UIMenuController。
    private func presentEditMenu(webView: WKWebView, rectInWebView: CGRect) {
        // 選択が無い(全選択で何も選べなかった)場合は矩形が空になるので出さない。
        guard rectInWebView.width > 0.5 || rectInWebView.height > 0.5 else { return }
        if #available(iOS 16.0, *) {
            let interaction: UIEditMenuInteraction
            if let existing = self.selectionEditMenuInteraction as? UIEditMenuInteraction {
                interaction = existing
                if interaction.view !== webView {
                    interaction.view?.removeInteraction(interaction)
                    webView.addInteraction(interaction)
                }
            } else {
                interaction = UIEditMenuInteraction(delegate: nil)
                webView.addInteraction(interaction)
                self.selectionEditMenuInteraction = interaction
            }
            let point = CGPoint(x: rectInWebView.midX, y: max(rectInWebView.minY, 0))
            let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: point)
            interaction.presentEditMenu(with: config)
        } else {
            let menu = UIMenuController.shared
            webView.becomeFirstResponder()
            menu.showMenu(from: webView, rect: rectInWebView)
        }
    }

    // 長押しメニュー削減が ON の時は menuItemsNotRemoved に .selectAll がある時だけ表示する。OFF なら常に表示。
    func shouldShowSelectAllMenuItem() -> Bool {
        return RealmUtil.RealmBlock { (realm) -> Bool in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return true }
            if globalState.isMenuItemIsAddNovelSpeakerItemsOnly {
                return globalState.menuItemsNotRemoved.contains(MenuItemsNotRemovedType.selectAll.rawValue)
            }
            return true
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        // 発話中は「ここから発話開始」以外の長押しメニューを出さない(通常版と同じ理由)。
        if StorySpeaker.shared.isPlayng {
            if action == #selector(self.speakFromHere(sender:)) {
                return self.isScrollFollowSuspended
            }
            return false
        }
        if action == #selector(self.speakFromHere(sender:)) {
            return false
        }
        if action == #selector(self.selectAllText(sender:)) {
            return shouldShowSelectAllMenuItem()
        }
        return super.canPerformAction(action, withSender: sender)
    }
}

#if targetEnvironment(macCatalyst)
#if false
extension WebSpeechViewController: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: { suggestActions in
            
        })
    }
    
}
#endif
#endif // targetEnvironment(macCatalyst)
