//
//  AppDelegate.swift
//  NovelSpeaker
//
//  Created by Codex on 2026/03/21.
//

import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    #if targetEnvironment(macCatalyst)
    static var isHeadlessLaunch = false
    #endif

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        #if targetEnvironment(macCatalyst)
        // コマンドライン引数(--scrape-inspect)指定時は、UIも重いpreflight(CloudKit/Realm)も行わず、
        // SiteInfo検査だけして stdout にレポートを吐いて exit する。
        // runPreflight() より前に出すのは、検査エンジンが CloudKit を必要とせず、
        // かつ headless 起動(cron/launchd)では iCloud コンテナ初期化が落ちうるため。
        if AppLaunchCoordinator.runScrapeInspectionCLIIfRequested() {
            Self.isHeadlessLaunch = true
            return true
        }
        #endif

        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return DeveloperAuthoredProfile.localOnly }
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(storefrontDidChange), name: StorefrontFeaturePolicy.changed, object: nil)
        StorefrontFeaturePolicy.start()
        guard AppLaunchCoordinator.runPreflight() else {
            return false
        }
        NotificationCenter.default.addObserver(self, selector: #selector(startIrodoriModelWarmup), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cancelIrodoriModelWarmup), name: UIApplication.didEnterBackgroundNotification, object: nil)
        startIrodoriModelWarmup()
        return true
    }

    private var optionalAudioStartup: Task<Void, Never>?
    private(set) var irodoriModelStartup: Task<Void, Never>?

    @objc private func startIrodoriModelWarmup() {
        #if !targetEnvironment(macCatalyst)
        guard irodoriModelStartup == nil, StorefrontFeaturePolicy.allowsOptionalFeatures,
              UIApplication.shared.applicationState != .background else { return }
        // 色表示が使うモデルの識別情報だけを準備する。合成やモデル取得は始めない。
        irodoriModelStartup = Task.detached(priority: .utility) {
            guard !NiftyUtility.isTesting(), !Task.isCancelled,
                  StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
            try? IrodoriVoiceAssetStore.shared.prepareModel()
        }
        #endif
    }

    @objc private func cancelIrodoriModelWarmup() {
        irodoriModelStartup?.cancel()
        irodoriModelStartup = nil
    }

    @objc private func storefrontDidChange() {
        if StorefrontFeaturePolicy.isRestricted {
            cancelIrodoriModelWarmup()
            optionalAudioStartup?.cancel()
            optionalAudioStartup = nil
            VoicevoxCacheGenerator.shared.stop()
            VoicevoxVoiceModelDownloader.shared.cancelAll()
            AIConnectionEnvironment.shared.connection.cancel()
            AIConnectionEnvironment.shared.compatible.cancel()
        } else if StorefrontFeaturePolicy.allowsOptionalFeatures {
            startIrodoriModelWarmup()
            guard optionalAudioStartup == nil else { return }
            optionalAudioStartup = Task { await AppLaunchCoordinator.prepareOptionalAudio() }
            VoicevoxVoiceModelDownloader.shared.resumePendingDownloadsIfNeeded()
        }
    }

    func application(_ app: UIApplication, open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return false }
        #endif
        return NovelSpeakerUtility.ProcessURL(url: url)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return }
        #endif
        if ActivityIndicatorManager.isVisualUITesting { return }
        if ManualDialogueUITestFixture.enabled { return }
        NSLog("application will terminate")
        GlobalDataSingleton.getInstance()?.saveContext()
        let queuedCount = NovelDownloadQueue.DownloadFlush()
        NovelSpeakerUtility.ForceStopSpeech()
        if RealmUtil.IsUseCloudRealm() {
            RealmUtil.CloudPull()
        }
        RealmUtil.sync()
        if queuedCount > 0 {
            Thread.sleep(forTimeInterval: 3.0)
        }
        RealmUtil.sync()
    }

    /// 背面で走らせていた取得(VOICEVOXの音声モデル)が終わって、OS がアプリを起こしてきた。
    ///
    /// **completionHandler を呼ばないと、次から背面で走らせてもらえなくなる。**
    /// 実際の後始末が終わったところで呼びたいので、ダウンローダに預ける。
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { completionHandler(); return }
        #endif
        guard identifier == VoicevoxVoiceModelDownloader.sessionIdentifier else {
            completionHandler()
            return
        }
        VoicevoxVoiceModelDownloader.shared.backgroundEventsCompletionHandler = completionHandler
        VoicevoxVoiceModelDownloader.shared.resumePendingDownloadsIfNeeded()
    }

    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
        if DeveloperAuthoredProfile.selectedBundle { return }
        #endif
        if #available(iOS 13.0, *) {
            MenuButtonHandler.buildMenuHandler(builder: builder)
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITestingAllowRotation") {
            return .all
        }
        #endif
        return NovelSpeakerUtility.supportRotationMask
    }
}
