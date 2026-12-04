//
//  AppLaunchCoordinator.swift
//  NovelSpeaker
//
//  Created by Codex on 2026/03/21.
//

import UIKit

@objcMembers
final class AppLaunchCoordinator: NSObject {
    @objc(runPreflight)
    static func runPreflight() -> Bool {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return DeveloperAuthoredProfile.localOnly }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-ReaderAudioColorsResetFixture") { UserDefaults.standard.removeObject(forKey: ReaderAudioColorPreference.key) }
        if ActivityIndicatorManager.isVisualUITesting { NovelSpeakerUtility.supportRotationMask = .all; return true }
        if IrodoriVoiceRegistrationUITestFixture.enabled { return true }
        #endif
        if ManualDialogueUITestFixture.enabled { return true }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestingAllowRotation") {
            NovelSpeakerUtility.supportRotationMask = .all
        }
        #endif

        guard NovelSpeakerUtility.CheckRealmReadable() else {
            fatalError("Realm is not readable at launch")
        }

        if !NiftyUtility.isTesting() {
            NovelSpeakerUtility.StartAllLongLivedOperationIDWatcher()
        }
        NovelSpeakerUtility.PreloadPrivacyTrackingBlockRuleListIfNeeded()
        return true
    }

    @MainActor
    @objc(createInitialRootViewController)
    static func createInitialRootViewController() -> UIViewController {
        #if DEBUG && targetEnvironment(simulator)
        if ActivityIndicatorManager.isVisualUITesting { return UINavigationController(rootViewController: ActivityIndicatorVisualFixture()) }
        if IrodoriVoiceRegistrationUITestFixture.enabled, #available(iOS 16, *) { return IrodoriVoiceRegistrationUITestFixture.root() }
        if ManualDialogueUITestFixture.enabled, #available(iOS 16, *), ProcessInfo.processInfo.arguments.contains("-AIAnalysisTesting") { return AIAnalysisUIFixture.root() }
        if ManualDialogueUITestFixture.enabled, #available(iOS 16, *), ProcessInfo.processInfo.arguments.contains("-AIConnectionTesting") { return AIConnectionUIFixture.root() }
        if ManualDialogueUITestFixture.enabled { return ManualDialogueUITestFixture.root() }
        #endif
        let context = AppLaunchContextBuilder.build()
        return AppRootViewControllerFactory.create(context: context)
    }

    @objc(runPostLaunchWithRootViewController:)
    static func runPostLaunch(rootViewController: UIViewController) {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return }
        #endif
        if ActivityIndicatorManager.isVisualUITesting { ActivityIndicatorManager.configureDisplay(); return }
        if IrodoriConfiguration.isRegistrationUITesting { return }
        if ManualDialogueUITestFixture.enabled { return }
        NiftyUtility.RegisterToplevelViewController(viewController: rootViewController)
        NovelSpeakerUtility.RemoveInvalidKeyDataFromCookieStorage(storage: HTTPCookieStorage.shared)
        ActivityIndicatorManager.configureDisplay()
        configurePreferredFontsForTextStyle()
        NovelDownloadQueue.shared.RegisterBackgroundProcess()
        NovelDownloadQueue.shared.StartBackgroundFetchIfNeeded()
        NovelDownloadQueue.shared.ClearDownloadCountBadge()
        NiftyUtility.StartiCloudDataVersionChecker()
        NovelSpeakerUtility.CleanBackupFolder()
        ImportFromWebPageViewController.ClearDownloadTemporaryDirectory()
        // 読み替えの「適用する音声合成」を一度だけ書き込む。
        // 読み上げの組み立てより先に済ませておく(組み立て側の照合を減らすのが目的なので)。
        NovelSpeakerUtility.MigrateSpeechModEngineTypesIfNeeded()
        // 強制終了された時に失った読み上げ位置を、控えから書き戻す。
        // 書き戻しはここ(起動時)の1回だけで、それ以外の場面の挙動は変わらない。
        applyReadingPositionBreadcrumbIfNeeded()
        NovelSpeakerUtility.StartPrivacyTrackingBlockRuleListRefreshTimerIfNeeded()
        WatchSessionCoordinator.shared.start()
        #if !targetEnvironment(macCatalyst)
        if !NiftyUtility.isTesting() {
            IrodoriVoiceAssetStore.shared.startObserving()
        }
        #endif
        PhoneWidgetDataUpdater.startObserving()
        PhoneWidgetDataUpdater.update()
        // バックグラウンド再生時の CPU 上限(60秒平均80%)超過によるプロセス強制終了を避けるため、
        // アプリ状態・電源状態の監視を開始する(VoicevoxPrefetchThrottle 参照)。
        VoicevoxPrefetchThrottleMonitor.shared.start()
        // 「設定」アプリから音声をダウンロードして戻ってきた時に、
        // 覚えている「既定の音声」を捨てる。
        // (RealmSpeakerSetting.voiceIdentifier の既定値の計算は重いので覚えているが、
        //  覚えっぱなしだと、案内どおり音声を追加した人にこそ反映されない事になる)
        #if !os(watchOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            RealmSpeakerSetting.ClearCachedBestVoiceIdentifier()
        }
        #endif
    }

    @nonobjc @MainActor
    static func prepareOptionalAudio() async {
        guard !NiftyUtility.isTesting(), !Task.isCancelled,
              StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        #if !targetEnvironment(macCatalyst)
        _ = await Task.detached(priority: .utility) { try? IrodoriVoiceAssetStore.shared.prepareModel() }.value
        #endif
        guard !Task.isCancelled, StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        // 使われない音声モデルの取り残しを掃除する。
        // 新しい形式を置いた直後に消しているので普通は何も無いが、
        // その最中にアプリが落ちると60MB級が居座ってしまうため、念のため。
        // (ディレクトリを2回読むだけなので、何も無ければ一瞬で終わる)
        let freed = VoicevoxVoiceModelStore.shared.removeSupersededDuplicates()
        if freed > 0 {
            AppInformationLogger.AddLog(
                message: "使われていない音声モデルを片付けました(\(freed / 1024 / 1024)MB)",
                isForDebug: true)
        }
        // 音に影響する入力が変わって版が上がった時、古い版を丸ごと捨てる。
        // これが無いと「辞書を直したのに古い音が鳴り続ける」事になる。
        // 「読みの修正」で指定された VOICEVOX 用の読みとアクセントを先に組み立てる。
        // ディスクキャッシュの鍵にはこれが混ざるので、この後の後始末や
        // setUp より**前**に済ませておかないと、鍵の食い違いで
        // 作り置きを取り違える(古い方を消してしまう)。
        // 配布されている音声モデルの一覧を取り直す。
        // 新しいキャラが増えた時にアプリの更新を待たせないため。
        // 取れなくても同梱の一覧を使うので、ここで失敗しても支障は無い。
        await VoicevoxVoiceModelCatalogLoader.refreshRemoteFile()
        guard !Task.isCancelled, StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
        NovelSpeakerUtility.ReloadVoicevoxUserDictionary()
        let staleAudio = VoicevoxDiskCacheStore.shared.removeOutdatedLayouts()
        if staleAudio > 0 {
            AppInformationLogger.AddLog(
                message: "古い作り方のVOICEVOX音声を片付けました(\(staleAudio / 1024 / 1024)MB)",
                isForDebug: true)
        }
        await VoicevoxCore.setUpFromBundleIfNeeded()
    }

    /// 前回の実行が強制終了で終わっていた場合に、控えておいた読み上げ位置を栞へ書き戻す。
    ///
    /// 読み上げ中の栞は章の切れ目でしか Realm に書かれないため、章の途中で殺されると
    /// 章の頭まで戻ってしまう。ブロック境界の位置を UserDefaults に控えてあるので、
    /// それが「今の栞と同じ章で、かつその先」を指している時だけ書き戻す
    /// (判断の詳細は ReadingPositionBreadcrumbStore.shouldApply)。
    private static func applyReadingPositionBreadcrumbIfNeeded() {
        guard let breadcrumb = ReadingPositionBreadcrumbStore.load() else { return }
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let story = RealmStoryBulk.SearchStoryWith(realm: realm, storyID: breadcrumb.storyID) else {
                // 章そのものが無くなっている(小説を消した等)。控えも捨てる。
                ReadingPositionBreadcrumbStore.clear()
                return
            }
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: breadcrumb.novelID) else {
                ReadingPositionBreadcrumbStore.clear()
                return
            }
            let currentStoryID = novel.m_readingChapterStoryID
            let currentLocation = story.readLocation(realm: realm)
            guard ReadingPositionBreadcrumbStore.shouldApply(
                    breadcrumb,
                    currentStoryID: currentStoryID,
                    currentLocation: currentLocation) else {
                ReadingPositionBreadcrumbStore.clear()
                return
            }
            guard breadcrumb.location <= story.content.unicodeScalars.count else {
                ReadingPositionBreadcrumbStore.clear()
                return
            }
            RealmUtil.WriteWith(realm: realm) { (realm) in
                story.SetCurrentReadLocationWith(realm: realm, location: breadcrumb.location)
            }
            AppInformationLogger.AddLog(
                message: "前回の終了時に記録した読み上げ位置(\(currentLocation) → \(breadcrumb.location))を書き戻しました",
                isForDebug: true)
            ReadingPositionBreadcrumbStore.clear()
        }
    }

    #if targetEnvironment(macCatalyst)
    // 着手順4(改): Catalyst をコマンドラインから「検査だけして終了」させるワンショットモード。
    // 常駐(Timer/スケジューラ)させず、launchd 等が定期起動 → 検査 → stdout にレポート → exit、という運用を想定。
    // 起動引数 `--scrape-inspect`、または環境変数 NOVELSPEAKER_SCRAPE_INSPECT=1 で有効。
    // stdout には他のログも混ざるため、レポートは BEGIN/END マーカーで囲んで FileHandle で直接書き出す。
    // 終了コード: NG または ERROR が1件でもあれば 1、それ以外(OK/WARN/SKIP/ROBOTSのみ)は 0。
    private static var cliInspector: ScrapeInspector?
    // URL検査モードで完了まで StoryFetcher を保持する(headless httpClient ごと生かす)。
    private static var cliFetcher: StoryFetcher?
    // DOMダンプモードで完了まで headless クライアントを保持する。
    private static var cliHeadlessClient: HeadlessHttpClient?

    @discardableResult
    static func runScrapeInspectionCLIIfRequested() -> Bool {
        let args = CommandLine.arguments
        let env = ProcessInfo.processInfo.environment

        // モードA(checkTargets 量産用): 任意URLを本番SiteInfoで1ページ取得し、取れた項目を JSON 行で出す。
        //   NovelSpeaker --scrape-inspect-url <URL> [<URL> ...]
        //   または 環境変数 NOVELSPEAKER_SCRAPE_INSPECT_URL に空白/改行区切りでURL列。
        // 1URLにつき1行 `NOVELSPEAKER_SCRAPE_INSPECT_URL_LINE {json}` を逐次出力(途中で落ちても結果が残る)。
        // 最後に `NOVELSPEAKER_SCRAPE_INSPECT_URL_DONE` を出して exit(0)。
        if let flagIndex = args.firstIndex(of: "--scrape-inspect-url") {
            let urlStrings = Array(args[(flagIndex + 1)...]).filter { !$0.hasPrefix("-") }
            runScrapeInspectURL(urlStrings: urlStrings)
            return true
        }
        if let urlEnv = env["NOVELSPEAKER_SCRAPE_INSPECT_URL"], urlEnv.contains(where: { !$0.isWhitespace }) {
            let urlStrings = urlEnv.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            runScrapeInspectURL(urlStrings: urlStrings)
            return true
        }

        // モードC(選択子オーサリング用): URLを強制headlessで描画し、描画後(ハイドレート済み)DOMを出力する。
        //   NovelSpeaker --dump-rendered-html <URL> [--wait <秒>] [--timeout <秒>] [--ua <UserAgent>]
        //   SiteInfo には依存しない(matchするしないに関わらず必ず headless で取得)。
        //   出力: `NOVELSPEAKER_DUMP_HTML_BEGIN <url>` の次行から outerHTML、末尾に `NOVELSPEAKER_DUMP_HTML_END`。
        //   --timeout は Erik のロード(=メイン文書ナビ完了 didFinish)待ちのタイムアウト秒。既定10秒。
        //   計測用に stderr へ `NOVELSPEAKER_DUMP_TIMING ...`(ナビ開始→完了/失敗までの実時間)を出す。
        if let flagIndex = args.firstIndex(of: "--dump-rendered-html") {
            let positional = Array(args[(flagIndex + 1)...]).first(where: { !$0.hasPrefix("-") })
            var waitSec: Double = 6
            if let wi = args.firstIndex(of: "--wait"), wi + 1 < args.count, let w = Double(args[wi + 1]) { waitSec = w }
            var timeoutSec: Double = 10
            if let ti = args.firstIndex(of: "--timeout"), ti + 1 < args.count, let t = Double(args[ti + 1]) { timeoutSec = t }
            var userAgent: String? = env["NOVELSPEAKER_DUMP_UA"]
            if let ui = args.firstIndex(of: "--ua"), ui + 1 < args.count { userAgent = args[ui + 1] }
            runDumpRenderedHTML(urlString: positional, waitSec: waitSec, timeoutSec: timeoutSec, userAgent: userAgent)
            return true
        }

        // モードD(キャッシュ整理): SiteInfo のキャッシュ(ファイルキャッシュ + URLCacheのHTTP応答)を
        //   アプリ内の正規ルート(StoryHtmlDecoder.ClearSiteInfo)でクリアする。シェルから cache ファイルを直接
        //   rm すると URLCache が中途半端になりがちなので、こちらで安全に消す。
        //   NovelSpeaker --clear-siteinfo-cache
        if args.contains("--clear-siteinfo-cache") {
            runClearSiteInfoCache()
            return true
        }

        // モードB(既存): 登録済み checkTargets を全件検査。
        guard args.contains("--scrape-inspect") || env["NOVELSPEAKER_SCRAPE_INSPECT"] == "1" else {
            return false
        }

        // 検査は「いま本番(公開シート)に入っている checkTargets」を対象にしたい。
        // 通常の SiteInfo ロードは 24h のファイルキャッシュを使うため、CLI 起動時に古いキャッシュが
        // あると検査対象が陳腐化する(例: シート反映直後でもキャッシュ時代の数件しか見ない)。
        // ここでキャッシュ期限を 0 にして、検査前に必ず最新の SiteInfo を取り直させる。
        StoryHtmlDecoder.shared.cacheFileExpireTimeinterval = 0

        let inspector = ScrapeInspector()
        // InspectAll は内部で [weak self] を使うため、完了まで外側で保持する。
        cliInspector = inspector
        inspector.InspectAll { results in
            let report = ScrapeInspector.report(results: results)
            let hasProblem = results.contains { $0.status == .ng || $0.status == .error }
            let body = "<<<NOVELSPEAKER_SCRAPE_INSPECT_BEGIN>>>\n"
                + report
                + "\n<<<NOVELSPEAKER_SCRAPE_INSPECT_END exit=\(hasProblem ? 1 : 0)>>>\n"
            FileHandle.standardOutput.write(Data(body.utf8))
            exit(hasProblem ? 1 : 0)
        }
        return true
    }

    // --clear-siteinfo-cache の本体。アプリ内の正規ルート(StoryHtmlDecoder.ClearSiteInfo)で
    // SiteInfo のファイルキャッシュと URLCache のHTTP応答キャッシュをまとめてクリアする。
    // 削除は内部で非同期(GetNovelSpeakerRemoteConfig コールバック)に行われるので、少し待ってから exit する。
    private static func runClearSiteInfoCache() {
        StoryHtmlDecoder.shared.ClearSiteInfo()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            FileHandle.standardOutput.write(Data("NOVELSPEAKER_SITEINFO_CACHE_CLEARED\n".utf8))
            exit(0)
        }
    }

    // --scrape-inspect-url の本体。SiteInfo をロードしてから URL を逐次取得し、結果を JSON 行で出力する。
    private static func runScrapeInspectURL(urlStrings: [String]) {
        let fetcher = StoryFetcher()
        cliFetcher = fetcher
        let decoder = StoryHtmlDecoder.shared
        decoder.WaitLoadSiteInfoReady { _ in
            DispatchQueue.main.async {
                processInspectURL(urlStrings: urlStrings, index: 0, fetcher: fetcher, decoder: decoder)
            }
        }
    }

    private static func processInspectURL(urlStrings: [String], index: Int, fetcher: StoryFetcher, decoder: StoryHtmlDecoder) {
        if index >= urlStrings.count {
            FileHandle.standardOutput.write(Data("NOVELSPEAKER_SCRAPE_INSPECT_URL_DONE\n".utf8))
            exit(0)
        }
        let urlString = urlStrings[index]
        var finished = false
        func done(_ dict: [String: Any]) {
            DispatchQueue.main.async {
                if finished { return }
                finished = true
                emitInspectURLLine(dict)
                // 連続アクセスはサイトに優しく一定間隔を空ける。
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    processInspectURL(urlStrings: urlStrings, index: index + 1, fetcher: fetcher, decoder: decoder)
                }
            }
        }
        guard let url = URL(string: urlString) else {
            done(["url": urlString, "ok": false, "error": "invalid URL"])
            return
        }
        // success/failed のどちらも来ない場合に詰まらないようウォッチドッグ。
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) {
            done(buildInspectURLDict(urlString: urlString, state: nil, fetcher: fetcher, decoder: decoder, error: "timeout"))
        }
        fetcher.InspectFetchSinglePage(url: url, cookieString: "", successAction: { state in
            done(buildInspectURLDict(urlString: urlString, state: state, fetcher: fetcher, decoder: decoder, error: nil))
        }, failedAction: { _, message in
            done(buildInspectURLDict(urlString: urlString, state: nil, fetcher: fetcher, decoder: decoder, error: message))
        })
    }

    // 1URL分の取得結果を JSON 化可能な辞書にまとめる。
    private static func buildInspectURLDict(urlString: String, state: StoryState?, fetcher: StoryFetcher, decoder: StoryHtmlDecoder, error: String?) -> [String: Any] {
        var dict: [String: Any] = ["url": urlString]
        if let finalURL = fetcher.httpClient.GetCurrentURL()?.absoluteString {
            dict["finalUrl"] = finalURL
        }
        // このURLにマッチする SiteInfo(fallback の //body 以外を優先)を1件、参考情報として添える。
        let matched = decoder.SearchSiteInfoArrayFrom(urlString: urlString)
        if let first = matched.first(where: { ($0.name?.isEmpty == false) }) ?? matched.first {
            var si: [String: Any] = ["isNeedHeadless": first.isNeedHeadless]
            if let n = first.name { si["name"] = n }
            if let p = first.url?.pattern { si["urlPattern"] = p }
            dict["matchedSiteInfo"] = si
        }
        guard let state = state else {
            dict["ok"] = false
            dict["error"] = error ?? "unknown error"
            return dict
        }
        dict["ok"] = true
        // 実際に本文を取り出した SiteInfo。matchedSiteInfo(URLがマッチしただけ)とは別物で、
        // usedFallbackSiteInfo が true なら「本命の pageElement が外れて //body が拾った」状態。
        if let decodedBy = state.decodedSiteInfoName { dict["decodedBySiteInfo"] = decodedBy }
        dict["usedFallbackSiteInfo"] = state.isDecodedByFallbackSiteInfo
        dict["present"] = [
            "content": (state.content?.isEmpty == false),
            "title": (state.title?.isEmpty == false),
            "author": (state.author?.isEmpty == false),
            "subtitle": (state.subtitle?.isEmpty == false),
            "tag": !state.tagArray.isEmpty,
            "firstPageLink": (state.firstPageLink != nil),
            "nextLink": (state.nextUrl != nil),
            "nextButton": (state.nextButton != nil),
            "firstPageButton": (state.firstPageButton != nil),
        ]
        var values: [String: Any] = [:]
        if let t = state.title, !t.isEmpty { values["title"] = t }
        if let a = state.author, !a.isEmpty { values["author"] = a }
        if let s = state.subtitle, !s.isEmpty { values["subtitle"] = s }
        if !state.tagArray.isEmpty { values["tag"] = state.tagArray }
        if let f = state.firstPageLink?.absoluteString { values["firstPageLink"] = f }
        if let n = state.nextUrl?.absoluteString { values["nextUrl"] = n }
        if let c = state.content {
            values["contentLength"] = c.count
            values["contentHead"] = String(c.prefix(120))
        }
        dict["values"] = values
        return dict
    }

    private static func emitInspectURLLine(_ dict: [String: Any]) {
        let json: String
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            json = str
        } else {
            json = "{\"url\":\"?\",\"ok\":false,\"error\":\"json serialize failed\"}"
        }
        FileHandle.standardOutput.write(Data(("NOVELSPEAKER_SCRAPE_INSPECT_URL_LINE " + json + "\n").utf8))
    }

    // --dump-rendered-html の本体。SiteInfo に依存せず、URL を強制 headless で描画して outerHTML を出力する。
    // 選択子(pageElementV2)を作るために「ハイドレート済みDOM」を確認する用途。JS描画を待つため waitSec 秒待ってから取得する。
    private static func runDumpRenderedHTML(urlString: String?, waitSec: Double, timeoutSec: Double, userAgent: String?) {
        guard let urlString = urlString, let url = URL(string: urlString) else {
            FileHandle.standardOutput.write(Data("NOVELSPEAKER_DUMP_HTML_ERROR invalid URL\n".utf8))
            exit(1)
        }
        let client = HeadlessHttpClient()
        cliHeadlessClient = client
        if let userAgent = userAgent, !userAgent.isEmpty {
            client.overrideUserAgent(userAgentString: userAgent)
        }
        // 計測用: ナビ開始時刻。Erik ロード(=メイン文書 didFinish 待ち)の完了/失敗までの実時間を測る。
        let navStart = Date()
        func emitTiming(_ phase: String, extra: String = "") {
            let elapsed = Date().timeIntervalSince(navStart)
            let line = String(format: "NOVELSPEAKER_DUMP_TIMING url=%@ phase=%@ elapsed=%.3f timeout=%.1f%@\n", urlString, phase, elapsed, timeoutSec, extra.isEmpty ? "" : " " + extra)
            FileHandle.standardError.write(Data(line.utf8))
        }
        var finished = false
        func emit(html: String?, error: String?) {
            DispatchQueue.main.async {
                if finished { return }
                finished = true
                if let html = html {
                    let body = "NOVELSPEAKER_DUMP_HTML_BEGIN \(urlString)\n" + html + "\nNOVELSPEAKER_DUMP_HTML_END\n"
                    FileHandle.standardOutput.write(Data(body.utf8))
                    exit(0)
                } else {
                    FileHandle.standardOutput.write(Data("NOVELSPEAKER_DUMP_HTML_ERROR \(error ?? "unknown")\n".utf8))
                    exit(1)
                }
            }
        }
        // success/error のどちらも来ない場合に詰まらないようウォッチドッグ(ロード待ち + 描画待ち + 余裕)。
        // timeoutSec を伸ばした計測でもウォッチドッグが先に発火しないよう timeoutSec を加味する。
        DispatchQueue.main.asyncAfter(deadline: .now() + waitSec + timeoutSec + 30) {
            emitTiming("watchdog")
            emit(html: nil, error: "watchdog timeout")
        }
        client.HttpRequest(url: url, timeoutInterval: timeoutSec, cookieString: "", successResultHandler: { _ in
            emitTiming("loadFinished")
            // ページロード完了後、JSのハイドレーション/後読みを待ってから DOM を取り出す。
            // Erik の evaluate ラッパーは巨大文字列の取り出しに失敗するため WKWebView へ直接評価する。
            DispatchQueue.main.asyncAfter(deadline: .now() + waitSec) {
                client.webView.evaluateJavaScript("document.documentElement.outerHTML") { result, error in
                    if let html = result as? String {
                        emitTiming("dom", extra: String(format: "htmlBytes=%d", html.utf8.count))
                        emit(html: html, error: nil)
                    } else {
                        emitTiming("dom", extra: "htmlBytes=0")
                        emit(html: nil, error: error?.localizedDescription ?? "outerHTML did not return a string")
                    }
                }
            }
        }, errorResultHandler: { error in
            emitTiming("loadError", extra: "err=\(error.localizedDescription)")
            emit(html: nil, error: error.localizedDescription)
        })
    }
    #endif

    private static func configurePreferredFontsForTextStyle() {
        UINavigationBar.appearance().titleTextAttributes = [
            .font: UIFont.preferredFont(forTextStyle: .headline),
        ]
        UIBarButtonItem.appearance().setTitleTextAttributes(
            [.font: UIFont.preferredFont(forTextStyle: .body)],
            for: .normal
        )
        UIBarButtonItem.appearance().setTitleTextAttributes(
            [.font: UIFont.preferredFont(forTextStyle: .body)],
            for: .highlighted
        )
        UITabBarItem.appearance().setTitleTextAttributes(
            [.font: UIFont.preferredFont(forTextStyle: .body)],
            for: .normal
        )
        UISegmentedControl.appearance().setTitleTextAttributes(
            [.font: UIFont.preferredFont(forTextStyle: .body)],
            for: .normal
        )
    }
}

private struct AppLaunchContext {
    let shouldOpenSafeMode: Bool
    let requiresMigration: Bool
}

private enum LaunchStoryboard: String {
    case main = "Main"
    case coreDataMigration = "coreDataMigration"
    case safeMode = "safeMode"
}

private enum AppLaunchContextBuilder {
    static func build() -> AppLaunchContext {
        let isICloudValid = validateICloudStatus()
        normalizeRealmStorage()

        let globalData = GlobalDataSingleton.getInstance()
        let shouldOpenSafeMode = NovelSpeakerUtility.CheckRestartFrequency(tickTime: 30, count: 3)
        let requiresMigration = (globalData?.isRequiredCoreDataMigration() ?? false)
            || CoreDataToRealmTool.IsNeedMigration()
            || !isICloudValid

        return AppLaunchContext(
            shouldOpenSafeMode: shouldOpenSafeMode,
            requiresMigration: requiresMigration
        )
    }

    private static func validateICloudStatus() -> Bool {
        guard RealmUtil.IsUseCloudRealm() else { return true }

        var isICloudValid = true
        let semaphore = DispatchSemaphore(value: 0)
        RealmUtil.CheckCloudAccountStatus { result, _ in
            isICloudValid = result
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 3)
        return isICloudValid
    }

    private static func normalizeRealmStorage() {
        if RealmUtil.IsUseCloudRealm() {
            if RealmUtil.CheckIsCloudRealmCreated() {
                RealmUtil.RemoveLocalRealmFile()
            }
            return
        }

        if RealmUtil.CheckIsLocalRealmCreated() {
            RealmUtil.RemoveCloudRealmFile()
        }
    }
}

private enum AppRootViewControllerFactory {
    static func create(context: AppLaunchContext) -> UIViewController {
        let storyboard: LaunchStoryboard
        if context.shouldOpenSafeMode {
            storyboard = .safeMode
        } else if context.requiresMigration {
            storyboard = .coreDataMigration
        } else {
            NovelSpeakerUtility.InsertDefaultSettingsIfNeeded()
            NovelSpeakerUtility.ForceOverrideHungSpeakStringToSpeechModSettings()
            NovelSpeakerUtility.NormalizeExistingNovelTitlesAndWritersToNFCIfNeeded()
            NovelSpeakerUtility.SeedMenuItemsNotRemovedDefaultsIfNeeded()
            storyboard = .main
        }

        return UIStoryboard(name: storyboard.rawValue, bundle: nil).instantiateInitialViewController()!
    }
}
