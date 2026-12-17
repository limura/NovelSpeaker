//
//  SettingsViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2017/11/11.
//  Copyright © 2017年 IIMURA Takuji. All rights reserved.
//

import UIKit
import MessageUI
import Eureka
import RealmSwift
import UniformTypeIdentifiers
import AVFAudio
import SwiftUI

final class CreditPageViewController: UIViewController {
    @IBOutlet private weak var creditsTextView: UITextView!

    override func viewDidLoad() {
        super.viewDidLoad()
        // Localize only the surrounding attribution labels, keeping project/creator names and license texts intact.
        let originalCredits = (creditsTextView.text ?? "")
            .replacingOccurrences(of: "------ NovelSpeaker アイコン ------", with: NSLocalizedString("Credits_NovelSpeakerIcon", comment: "App icon attribution"))
            .replacingOccurrences(of: "作成者: Mattz-P", with: NSLocalizedString("Credits_IconCreator", comment: "App icon creator"))
            .replacingOccurrences(of: "アイコン内素材:", with: NSLocalizedString("Credits_IconSource", comment: "Material used in the app icon"))
            .replacingOccurrences(of: "--------- 本をめくる音１ --------", with: NSLocalizedString("Credits_PageTurnSound", comment: "Page-turn sound attribution"))
            .replacingOccurrences(of: "作者名：赤バンダナ犬", with: NSLocalizedString("Credits_PageTurnCreator", comment: "Page-turn sound creator"))
            .replacingOccurrences(of: "Open JTalk 辞書", with: NSLocalizedString("Credits_OpenJTalkDictionary", comment: "Open JTalk dictionary attribution"))
        title = NSLocalizedString("SettingTableViewController_RightNotation", comment: "Rights and licenses")
        let models = NSLocalizedString("Credits_IrodoriModelTerms", comment: "Model license instructions on the rights screen")
        let speechCredits = [
            NSLocalizedString("Credits_IrodoriHeading", comment: "Irodori-TTS credits heading"),
            "Irodori-TTS (Aratako)\nhttps://github.com/Aratako/Irodori-TTS",
            "speech.cpp\nhttps://github.com/nyosegawa/speech.cpp",
            NSLocalizedString("Credits_IrodoriPDD", comment: "DeNA PDD model and codec attribution") + "\nhttps://huggingface.co/dena-ai",
            NSLocalizedString("Credits_IrodoriCPU", comment: "Irodori-TTS CPU runtime attribution") + "\nhttps://github.com/nyosegawa/irodori-cpu",
            "ggml\nhttps://github.com/ggml-org/ggml",
            models
        ]
        let licenseTexts = ["speech.cpp", "irodori-cpu", "ggml", "Unicode-15.0.0"].compactMap { name -> String? in
            guard let url = Bundle.main.url(forResource: name, withExtension: "txt"),
                  let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else { return nil }
            return "------- \(name) -------\n" + text
        }
        let irodoriCredits = (speechCredits + licenseTexts).joined(separator: "\n\n")
        let insertionPoint = "[[IRODORI_CREDITS]]"
        creditsTextView.text = originalCredits.contains(insertionPoint)
            ? originalCredits.replacingOccurrences(of: insertionPoint, with: irodoriCredits)
            : originalCredits + "\n\n" + irodoriCredits
        creditsTextView.adjustsFontForContentSizeCategory = true
        creditsTextView.isSelectable = true
        creditsTextView.dataDetectorTypes = .link
        creditsTextView.accessibilityIdentifier = "RightsNotationText"
    }
}

class SettingsViewController: FormViewController, MFMailComposeViewControllerDelegate, RealmObserverResetDelegate, AppInformationAliveDelegate, UIDocumentBrowserViewControllerDelegate, UIDocumentPickerDelegate {
    #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
    private func showAuthoredPreviewResult(_ message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: ""), style: .cancel))
        present(alert, animated: true)
    }
    #endif
    var m_NarouContentCacheData:NarouContentCacheData? = nil
    var m_RubySwitchToggleHitCount = 0
    var notificationTokens:[NSObjectProtocol] = []
    
    var globalDataNotificationToken:NotificationToken? = nil
    private var requiredSettingsNotificationTokens: [NotificationToken] = []
    private(set) var isRequiredSettingsRepairPending = false
    private var isRemovingCloudData = false
    static let requiredSettingsRepairRowTag = "RequiredSettingsRepair"
    
    override func viewDidLoad() {
        super.viewDidLoad()
        BehaviorLogger.AddLog(description: "SettingsViewController viewDidLoad", data: [:])
        createSettingsTable()
        registerObserver()
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        AppInformationLogger.delegate = self
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        addNotificationCenter()
        refreshStorefrontRows()
        updateRequiredSettingsRepairRow()
    }
    
    private func refreshStorefrontRows() {
        ["StorefrontBufferedAudio", "StorefrontAI"].forEach { form.sectionBy(tag: $0)?.evaluateHidden() }
    }

    func handleAppInformationLogAction(action: AppInformationLogAction) {
        if action.actionType == NovelDownloadWriteDiagnostic.actionType {
            presentNovelDownloadDiagnosticMail(action: action)
            return
        }
        // 音声モデルが無いまま読み上げた時のお知らせから、取得画面へ。
        if StorefrontFeaturePolicy.allowsOptionalFeatures, let styleId = VoicevoxMissingModelNotice.styleId(from: action) {
            let manageViewController = VoicevoxVoiceModelManageViewController()
            self.navigationController?.pushViewController(manageViewController, animated: true)
            // 画面が出てから、その話者の音声モデルの取得を促す。
            DispatchQueue.main.async {
                VoicevoxVoiceModelConsentDialog.presentIfNotDownloaded(
                    on: manageViewController, styleId: styleId)
            }
            return
        }
        guard action.actionType == "openNovelImportSetting",
              let siteInfoId = action.payload["siteInfoId"]?.value as? String else { return }
        let scopeTypeString = action.payload["scopeType"]?.value as? String
        let novelID = action.payload["novelID"]?.value as? String
        let scopeType:RealmNovelImportSetting.ScopeType = scopeTypeString == "novel" ? .novel : .site
        // 最優先SiteInfo(ローカル保存分)も対象にするため effective を使う(先頭=最優先で同id ならローカルが先に当たる)。
        let siteInfoArray = StoryHtmlDecoder.shared.effectiveSiteInfoArrayArray.flatMap { $0 }.filter { $0.id == siteInfoId }
        guard let siteInfo = siteInfoArray.first else { return }
        let swiftUIView = RealmUtil.RealmBlock { realm in
            let setting = RealmNovelImportSetting.GetNovelImportSetting(realm: realm, scopeType: scopeType, siteInfoId: siteInfo.id, novelID: novelID)
            return NovelImportSettingTargetSelectionView(site: siteInfo, scopeType: scopeType, novelID: novelID, setting: setting?.thaw(), dismissOnRealmSettingChanged: true).environment(\.realmConfiguration, realm.configuration)
        }
        let hostingController = UIHostingController(rootView: swiftUIView)
        self.navigationController?.pushViewController(hostingController, animated: true)
    }

    private func presentNovelDownloadDiagnosticMail(action: AppInformationLogAction) {
        let presenter = navigationController?.topViewController ?? self
        guard MFMailComposeViewController.canSendMail() else {
            NiftyUtility.EasyDialogOneButton(viewController: presenter,
                title: NSLocalizedString("BugReportViewController_NoEMailApp_Title", comment: ""),
                message: NSLocalizedString("NovelDownloader_DiagnosticMail_NoMail", comment: ""),
                buttonTitle: nil, buttonAction: nil)
            return
        }
        guard let diagnostic = NovelDownloadWriteDiagnostic.from(action: action),
              let attachment = try? diagnostic.attachment() else {
            NiftyUtility.EasyDialogOneButton(viewController: presenter,
                title: NSLocalizedString("BugReportViewController_NoEMailApp_Title", comment: ""),
                message: NSLocalizedString("NovelDownloader_DiagnosticMail_Invalid", comment: ""),
                buttonTitle: nil, buttonAction: nil)
            return
        }
        let picker = MFMailComposeViewController()
        picker.mailComposeDelegate = self
        picker.setSubject(NSLocalizedString("NovelDownloader_DiagnosticMail_Subject", comment: ""))
        picker.setMessageBody(NovelDownloadWriteDiagnostic.mailBody(for: action), isHTML: false)
        picker.addAttachmentData(attachment, mimeType: "application/json",
                                 fileName: NovelDownloadWriteDiagnostic.attachmentName)
        NiftyUtility.presentSupportMail(picker, on: presenter)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        removeNotificationCenter()
    }
    
    deinit {
        AppInformationLogger.delegate = nil
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
    }
    
    func StopObservers(){
        globalDataNotificationToken = nil
        requiredSettingsNotificationTokens.removeAll()

    }
    func RestartObservers(){
        StopObservers()
        registerObserver()
    }
    
    func registerObserver() {
        RealmUtil.RealmBlock { (realm) -> Void in
            requiredSettingsNotificationTokens.removeAll()
            func changed() {
                DispatchQueue.main.async { [weak self] in self?.updateRequiredSettingsRepairRow() }
            }
            requiredSettingsNotificationTokens = [
                realm.objects(RealmGlobalState.self).observe { _ in changed() },
                realm.objects(RealmDisplaySetting.self).observe { _ in changed() },
                realm.objects(RealmSpeakerSetting.self).observe { _ in changed() }
            ]
            if let globalData = RealmGlobalState.GetInstanceWith(realm: realm) {
                self.globalDataNotificationToken = globalData.observe({ (change) in
                    switch change {
                    case .change(_, let properties):
                        var isHit = false
                        for property in properties {
                            switch property.name {
                            case "isSpeechWaitSettingUseExperimentalWait",
                                 "webImportBookmarkArray",
                                 "readedPrivacyPolicy",
                                 "m_bookSelfSortType",
                                 "fgColor",
                                 "bgColor",
                                 "currentWebSearchSite",
                                 "currentReadingNovelID",
                                 "autoSplitStringList",
                                 "defaultSpeakerID",
                                 "defaultDisplaySettingID",
                                 "searchInfoURL",
                                 "defaultSpeechModURL",
                                 "autopagerizeSiteInfoURL",
                                 "novelSpeakerSiteInfoURL",
                                 "speechViewButtonSettingArrayData",
                                 "cookieArrayData",
                                 "m_DisplayType",
                                 "bookshelfViewButtonSettingArrayData",
                                 "speechViewBottomButtonSettingArrayData",
                                 "isSpeechViewBottomButtonOverlapsChapterBar",
                                 "novelLikeOrder"
                                :
                                continue
                            default:
                                isHit = true
                                break
                            }
                        }
                        if isHit {
                            DispatchQueue.main.async {
                                self.form.removeAll()
                                self.createSettingsTable()
                            }
                        }
                    case .deleted:
                        break
                    default:
                        break
                    }
                    
                })
            }
        }
    }
    
    // TODO: バックアップファイルからのデータ読み込み完了後にこの Notification を呼ぶ
    func addNotificationCenter(){
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: StorefrontFeaturePolicy.changed, queue: .main) { [weak self] _ in
            self?.refreshStorefrontRows()
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.GlobalStateChanged, queue: .main) { (notification) in
            DispatchQueue.main.async {
                self.form.removeAll()
                self.createSettingsTable()
            }
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.RealmSettingChanged, queue: .main) { (notification) in
            DispatchQueue.main.async {
                self.form.removeAll()
                self.createSettingsTable()
            }
        }
    }

    func removeNotificationCenter(){
        NovelSpeakerNotificationTool.removeObserver(selfObject: ObjectIdentifier(self))
    }

    func requiredSettingsStatusForUI() -> NovelSpeakerUtility.RequiredSettingsStatus {
        return RealmUtil.RealmBlock { NovelSpeakerUtility.requiredSettingsStatus(realm: $0) }
    }

    func makeRequiredSettingsRepairRow() -> ButtonRow {
        return ButtonRow(Self.requiredSettingsRepairRowTag) {
            $0.cellStyle = .subtitle
            let status = self.requiredSettingsStatusForUI()
            $0.title = NSLocalizedString("RequiredSettingsRepair_Title", comment: "必須設定を修復する")
            $0.disabled = Condition(booleanLiteral: self.isRequiredSettingsRepairPending || status == .ready)
            $0.value = status == .ready ? NSLocalizedString("RequiredSettingsRepair_NotNeeded", comment: "修復の必要はありません") : nil
            $0.cell.textLabel?.numberOfLines = 0
        }.onCellSelection { [weak self] _, _ in self?.confirmRequiredSettingsRepair() }
        .cellUpdate { cell, row in
            cell.height = { UITableView.automaticDimension }
            cell.textLabel?.textAlignment = .left
            cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .body)
            cell.textLabel?.adjustsFontForContentSizeCategory = true
            cell.textLabel?.numberOfLines = 0
            cell.textLabel?.lineBreakMode = .byWordWrapping
            cell.detailTextLabel?.text = row.value
            cell.detailTextLabel?.font = UIFont.preferredFont(forTextStyle: .caption1)
            cell.detailTextLabel?.adjustsFontForContentSizeCategory = true
            cell.detailTextLabel?.numberOfLines = 0
            cell.detailTextLabel?.lineBreakMode = .byWordWrapping
            cell.detailTextLabel?.textColor = .gray
            if row.isDisabled { cell.textLabel?.textColor = .gray }
        }
    }

    func updateRequiredSettingsRepairRow() {
        guard let row = form.rowBy(tag: Self.requiredSettingsRepairRowTag) as? ButtonRow else { return }
        let status = requiredSettingsStatusForUI()
        row.title = NSLocalizedString("RequiredSettingsRepair_Title", comment: "必須設定を修復する")
        row.disabled = Condition(booleanLiteral: isRequiredSettingsRepairPending || status == .ready)
        row.value = status == .ready
            ? NSLocalizedString("RequiredSettingsRepair_NotNeeded", comment: "修復の必要はありません") : nil
        row.evaluateDisabled()
        row.updateCell()
    }

    func confirmRequiredSettingsRepair() {
        guard !isRequiredSettingsRepairPending else { return }
        let sourceIsCloud = RealmUtil.IsUseCloudRealm()
        let source = RealmUtil.RealmBlock { realm in
            (NovelSpeakerUtility.requiredSettingsStatus(realm: realm), realm.configuration.fileURL)
        }
        if source.0 == .ready { updateRequiredSettingsRepairRow(); return }
        if case .requiresDecision(let key) = source.0 {
            NiftyUtility.EasyDialogOneButton(viewController: self, title: nil,
                message: NSLocalizedString(key, comment: "自動で判断できない設定"), buttonTitle: nil, buttonAction: nil)
            return
        }
        isRequiredSettingsRepairPending = true
        updateRequiredSettingsRepairRow()
        let message = NSLocalizedString(sourceIsCloud ? "RequiredSettingsRepair_CloudExplanation" : "RequiredSettingsRepair_LocalExplanation", comment: "必須設定の修復説明")
        NiftyUtility.EasyDialogTwoButton(viewController: self,
            title: NSLocalizedString("RequiredSettingsRepair_Title", comment: "必須設定を修復する"), message: message,
            button1Title: NSLocalizedString("Cancel_button", comment: "キャンセル"), button1Action: { [weak self] in
                self?.isRequiredSettingsRepairPending = false
                self?.updateRequiredSettingsRepairRow()
            }, button2Title: NSLocalizedString("RequiredSettingsRepair_Confirm", comment: "修復する"), button2Action: { [weak self] in
                self?.performRequiredSettingsRepair(expectedCloud: sourceIsCloud, expectedURL: source.1)
            })
    }

    private func performRequiredSettingsRepair(expectedCloud: Bool, expectedURL: URL?) {
        defer {
            isRequiredSettingsRepairPending = false
            updateRequiredSettingsRepairRow()
        }
        var message: String
        do {
            guard RealmUtil.IsUseCloudRealm() == expectedCloud else {
                throw NSError(domain: "RequiredSettingsRepairSourceChanged", code: 1)
            }
            let realm = try RealmUtil.GetRealm()
            guard realm.configuration.fileURL == expectedURL else {
                throw NSError(domain: "RequiredSettingsRepairSourceChanged", code: 1)
            }
            let result = try NovelSpeakerUtility.repairRequiredSettings(realm: realm)
            if let key = result.decisionKey {
                message = NSLocalizedString(key, comment: "判断が必要")
            } else if result.changed {
                message = String(format: NSLocalizedString("RequiredSettingsRepair_Result", comment: "修復結果"), result.createdRecords, result.updatedReferences)
                // 開いている本文・編集や再生を破棄しない。監視の完全な再登録は再起動で行う。
                RestartObservers()
                NovelSpeakerNotificationTool.AnnounceGlobalStateChanged()
            } else {
                message = NSLocalizedString("RequiredSettingsRepair_NotNeeded", comment: "修復の必要はありません")
            }
        } catch {
            message = NSLocalizedString("RequiredSettingsRepair_Failed", comment: "保存先変更または書き込み失敗")
        }
        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: message,
            buttonTitle: nil, buttonAction: nil)
    }
    
    func NewAppInformationAlive() {
        DispatchQueue.main.async { [weak self] in self?.refreshAppInformationRow() }
    }

    private func refreshAppInformationRow() {
        if let row = form.rowBy(tag: "SettingsTableViewController_AppInformation_TAG") as? LabelRow {
            row.value = AppInformationLogger.isNewLogAlive() ? "❗" : ""
            row.updateCell()
        }
    }

    func updateTabBadge(hasUnreadLog: @escaping () -> Bool = AppInformationLogger.isNewLogAlive,
                        checkImportant: (@escaping (Bool) -> Void) -> Void = { done in
        NiftyUtility.CheckNewImportantImformation(hasNewInformationAlive: { done(!$0.isEmpty) },
                                                  hasNoNewInformation: { done(false) })
    }) {
        let item = navigationController?.tabBarItem ?? tabBarItem
        let knownImportant = (form.rowBy(tag: "SettingsTableViewController_Information_TAG") as? LabelRow)?.value == "❗"
        item?.badgeValue = (hasUnreadLog() || knownImportant) ? "!" : nil
        checkImportant { [weak item] unreadImportant in
            DispatchQueue.main.async {
                // The external announcement check may finish after a new local error arrives.
                item?.badgeValue = (hasUnreadLog() || unreadImportant) ? "!" : nil
            }
        }
    }
    
    #if false
    func addNewContent(globalData:GlobalDataSingleton, novelID:String, firstContent:String) -> String? {
        guard let url = URL(string: "https://test.example.com/\(novelID)") else { return nil }
        globalData.addNewContent(for: url, nextUrl: url, cookieParameter: "", title: novelID, author: "", firstContent: firstContent, viewController: self)
        return url.absoluteString
    }
    func addStory(globalData:GlobalDataSingleton, content:NarouContentCacheData, storyContent:String, count:Int) {
        for chapterNumber in 1..<(count+1) {
            globalData.updateStory(storyContent, chapter_number: Int32(chapterNumber), parentContent: content)
        }
    }
    #endif
    #if false
    func addNewNovel(title:String) -> String {
        return RealmUtil.RealmBlock { (realm) -> String in
            let novel = RealmNovel()
            novel.type = .UserCreated
            novel.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            novel.lastReadDate = Date(timeIntervalSince1970: 1)
            novel.lastDownloadDate = Date()
            RealmUtil.WriteWith(realm: realm) { (realm) in
                realm.add(novel, update: .modified)
            }
            return novel.novelID
        }
    }
    func createDummyStoryArray(content:String, novelID:String, count:Int, startChapterNumber: Int) -> [Story] {
        var result:[Story] = []
        for index in 0..<count {
            var story = Story()
            story.content = "\(index + startChapterNumber): \(content)".replacingOccurrences(of: "\u{00}", with: "")
            story.novelID = novelID
            story.chapterNumber = index + startChapterNumber
            result.append(story)
        }
        return result
    }
    func addDummDataToNovel(novelID:String, content:String, count:Int, startChapterNumber:Int) {
        RealmUtil.Write { (realm) in
            let storyArray = createDummyStoryArray(content: content, novelID: novelID, count: count, startChapterNumber: startChapterNumber)
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID), let lastStory = storyArray.last else { return }
            RealmStoryBulk.SetStoryArrayWith_new2(realm: realm, novelID: novelID, storyArray: storyArray)
            novel.m_lastChapterStoryID = lastStory.storyID
        }
    }
    func checkBulkCounts(novelID:String) {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let bulkArray = RealmStoryBulk.SearchStoryBulkWith(realm: realm, novelID: novelID) else { return }
            for bulk in bulkArray {
                print("bulk: \(bulk.chapterNumber)")
                if let storyArray = bulk.LoadStoryArray() {
                    print("  storyArray.count: \(storyArray.count)")
                    print("  storyArray.first.chapterNumber: \(storyArray.first?.chapterNumber ?? -1)")
                    print("  storyArray.last.chapterNumber: \(storyArray.last?.chapterNumber ?? -1)")
                    print("  storyArray[].chapterNumber: \(storyArray.map({$0.chapterNumber}))")
                }
            }
        }
    }
    var testTargetNovelID = ""
    #endif
    
    func createSettingsTable(){
        var section = Section()
        #if false
        section
        <<< ButtonRow() {
            $0.title = "べんちまーく！"
        }.onCellSelection({
            (cellOf, row) in
            func check_isDeleted_sorted() -> [BookShelfRATreeViewCellData] {
                let startTime = DispatchTime.now()
                defer {
                    FunctionExecutionMetrics.shared.RecordExecutionTime(startTime: startTime, functionName: "check_isDeleted_sorted")
                }
                let novels = RealmUtil.RealmBlock { realm in
                    return RealmNovel.GetAllObjectsWith(realm: realm)?.sorted(byKeyPath: "lastReadDate", ascending: false)
                }
                guard let novels = novels else { return [] }
                var result = [] as [BookShelfRATreeViewCellData]
                for novel in novels {
                    let data = BookShelfRATreeViewCellData()
                    data.childrens = nil
                    data.novelID = novel.novelID
                    data.title = novel.title
                    result.append(data)
                }
                return result
            }
            func check_sorted_isDeleted() -> [BookShelfRATreeViewCellData] {
                let startTime = DispatchTime.now()
                defer {
                    FunctionExecutionMetrics.shared.RecordExecutionTime(startTime: startTime, functionName: "check_sorted_isDeleted")
                }
                let novels = RealmUtil.RealmBlock { realm in
                    return realm.objects(RealmNovel.self).sorted(byKeyPath: "lastReadDate", ascending: false).filter("isDeleted = false")
                }
                var result = [] as [BookShelfRATreeViewCellData]
                for novel in novels {
                    let data = BookShelfRATreeViewCellData()
                    data.childrens = nil
                    data.novelID = novel.novelID
                    data.title = novel.title
                    result.append(data)
                }
                return result
            }
            let cds = check_isDeleted_sorted()
            let csd = check_sorted_isDeleted()
            print("cds: \(cds.count)")
            print("csd: \(csd.count)")
            let metrics = FunctionExecutionMetrics.shared.GetMetricsByString()
            print(metrics)
            UIPasteboard.general.string = metrics
            let alert = UIAlertController(
                title: "ベンチ結果",
                message: metrics,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
            self.present(alert, animated: true, completion: nil)
        })
        section
        <<< ButtonRow() {
            $0.title = "ベンチ結果表示"
        }.onCellSelection({ (cellOf, row) in
            let metrics = FunctionExecutionMetrics.shared.GetMetricsByString()
            print(metrics)
            UIPasteboard.general.string = metrics
            let alert = UIAlertController(
                title: "ベンチ結果",
                message: metrics,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
            self.present(alert, animated: true, completion: nil)
        })
        section
        <<< ButtonRow() {
            $0.title = "ベンチ結果print"
        }.onCellSelection({ (cellOf, row) in
            let metrics = FunctionExecutionMetrics.shared.GetMetricsByString()
            print(metrics)
            UIPasteboard.general.string = metrics
        })
        #endif
        #if false
            section
            <<< ButtonRow() {
                $0.title = "ダミーログ追加"
            }.onCellSelection({ (cellOf, row) in
                AppInformationLogger.AddLog(message: "テスト", isForDebug: true)
            })
            section
            <<< ButtonRow() {
                $0.title = "ターゲット追加"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.addNewNovel(title: "ダミーデータ \(Date().description)")
                self.testTargetNovelID = novelID
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(1..50)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ50", count: 50, startChapterNumber: 1)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(1..150)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ150", count: 150, startChapterNumber: 1)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(1..250)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ250", count: 250, startChapterNumber: 1)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(50..150)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ50-150", count: 100, startChapterNumber: 50)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(100..150)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ100-150", count: 50, startChapterNumber: 100)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ追加(150..350)"
            }.onCellSelection({ (cellOf, row) in
                let novelID = self.testTargetNovelID
                self.addDummDataToNovel(novelID: novelID, content: "ダミーデータ150-350", count: 200, startChapterNumber: 150)
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ダミーデータ Bulk内容確認"
            }.onCellSelection({ cellOf, row in
                let novelID = self.testTargetNovelID
                self.checkBulkCounts(novelID: novelID)
            })
            section
            <<< ButtonRow() {
                $0.title = "ことせかい の使い方 Bulk内容確認"
            }.onCellSelection({ cellOf, row in
                let novelID = "https://limura.github.io/NovelSpeaker/topics/jp/00001.html"
                self.checkBulkCounts(novelID: novelID)
            })
        #endif
            /*
            section
            <<< ButtonRow() {
                $0.title = "テストボタン"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (_, _) in
            })
            section
            <<< ButtonRow() {
                $0.title = "ファイルサイズを見る"
            }.onCellSelection({ (cellOf, row) in
                let fileManager = FileManager.default
                let path = "file:///var/mobile/Containers/Data/Application/F21AE010-D322-4F16-8B7B-6C92EB4FDA2A/Documents/Backup/NovelSpeakerBackup-202012110205.zip"
                guard let url = URL(string: path) else { return }
                print("target URL: \(url.absoluteString)")
                guard let attribute = try? fileManager.attributesOfItem(atPath: path) else {
                    print("attributesOfItem() failed.")
                    return
                }
                print(attribute)
            })
            section
            <<< ButtonRow() {
                $0.title = "小説追加"
            }.onCellSelection({ (cellOf, row) in
                guard let globalData = GlobalDataSingleton.getInstance() else { return }
                var storyText:String = ""
                for _ in 0..<1000 {
                    storyText += "0123456789あいうえおかきくけこかな漢字変換\n"
                }
                for no in 0..<1 {
                    let novelID = String(format: "%08d", no+1)
                    print(novelID)
                    if let ncode = self.addNewContent(globalData: globalData, novelID: novelID, firstContent: storyText), let content = globalData.searchNarouContent(fromNcode: ncode) {
                        self.addStory(globalData: globalData, content: content, storyContent: storyText, count: 100000)
                    }
                }
            })
            */
            section
            <<< LabelRow() { (row) in
                row.tag = "SettingsTableViewController_Information_TAG"
                row.title = NSLocalizedString("SettingsTableViewController_Information", comment: "お知らせ")
                DispatchQueue.main.async {
                    NiftyUtility.CheckNewImportantImformation(hasNewInformationAlive: { (text) in
                        DispatchQueue.main.async {
                            if text.count > 0 {
                                row.value = "❗"
                            }else{
                                row.value = ""
                            }
                            row.updateCell()
                        }
                    }, hasNoNewInformation: {
                        DispatchQueue.main.async {
                            row.value = ""
                            row.updateCell()
                        }
                    })
                }
                row.cell.accessoryType = .disclosureIndicator
                row.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                NiftyUtility.FetchNewImportantImformation(fetched: { (text, holeText) in
                    var informationText = NSLocalizedString("SettingsTableViewController_Information_NoImportantInformationAlived", comment: "今現在、重要なお知らせはありません。")
                    if text.count > 0 {
                        informationText = text
                    }
                    DispatchQueue.main.async {
                        NiftyUtility.SaveCheckedImportantInformation(text: text)
                        self.updateTabBadge()
                        if let row = self.form.rowBy(tag: "SettingsTableViewController_Information_TAG") as? LabelRow {
                            row.value = ""
                            row.updateCell()
                        }
                        NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("SettingsTableViewController_Information", comment: "お知らせ"))
                        .textView(content: informationText, heightMultiplier: 0.6)
                            .addButton(title: NSLocalizedString("SettingsTableViewController_Information_ShowOutdatedInformation", comment: "過去のお知らせを確認する"), callback: { (dialog) in
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: {
                                        NiftyUtility.EasyDialogMessageDialog(viewController: self, title: NSLocalizedString("SettingsTableViewController_Information_PastInformationTitle", comment: "過去のお知らせ"), message: holeText.replacingOccurrences(of: "#", with: "\n"), completion: nil)
                                    })
                                }
                            })
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK"),
                                   callback: { (dialog) in
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: false, completion: nil)
                            }
                        }).build(isForMessageDialog: true).show()
                    }
                }, err: {
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogOneButton(
                            viewController: self,
                            title: NSLocalizedString("SettingsTableViewController_Information", comment: "お知らせ"),
                            message: NSLocalizedString("SettingsTableViewController_Information_CanNotGetInformation", comment: "お知らせの読み込みに失敗しました。"),
                            buttonTitle: nil, buttonAction: nil)
                    }
                })
            })
            section
            <<< LabelRow() { (row) in
                row.tag = "SettingsTableViewController_AppInformation_TAG"
                row.title = NSLocalizedString("SettingsTableViewController_AppInformation", comment: "アプリ内エラーのお知らせ")
                row.cell.textLabel?.numberOfLines = 0
                if AppInformationLogger.isNewLogAlive() {
                    row.value = "❗"
                }else{
                    row.value = ""
                }
                row.cell.accessoryType = .disclosureIndicator
            }.onCellSelection({ (butonCellof, buttonRow) in
                DispatchQueue.main.async {
                    let swiftUIView = AppInformationLogListSwiftUIView(isIncludeDebugLog: false, actionHandler: { [weak self] action in
                        self?.handleAppInformationLogAction(action: action)
                    }, onLogsRead: { [weak self] in
                        self?.refreshAppInformationRow()
                        self?.updateTabBadge()
                    })
                    let hostingController = UIHostingController(rootView: swiftUIView)
                    self.navigationController?.pushViewController(hostingController, animated: true)
                }
            })
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_Speech", comment: "読み上げ"))
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SpeakerSettingsViewController_TitleText", comment:"話者・声色設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (_, _) in
                let nextViewController = SpeakerSettingsViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_SpeechModSettingsButtonTitle", comment:"話者変更設定(会話文等で声質を変えたりする設定)")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (_, _) in
                let nextViewController = SpeechSectionConfigsViewController()
                nextViewController.targetNovelID = RealmSpeechSectionConfig.anyTarget
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_SettingOfTheSpeechDelay", comment:"読み上げ時の間の設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (_, _) in
                let nextViewController = SpeechWaitSettingViewControllerSwift()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_CorrectionOfTheReading", comment:"読みの修正")
                $0.presentationMode = .segueName(segueName: "speechModSettingSegue", onDismiss: nil)
                $0.cell.textLabel?.numberOfLines = 0
            }
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_SettingOfTheTextSize", comment:"文字サイズの設定")
                $0.presentationMode = .segueName(segueName: "textSizeSettingSegue", onDismiss: nil)
                $0.cell.textLabel?.numberOfLines = 0
            }
            section
            <<< SwitchRow("OverrideRubySwitchRow") { (row) in
                row.title = NSLocalizedString("SettingTableViewController_OverrideRuby", comment:"ルビはルビだけ読む")
                row.cell.textLabel?.numberOfLines = 0
                row.value = false
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isOverrideRubyIsEnabled
                }
            }.onChange({ row in
                self.m_RubySwitchToggleHitCount += 1
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isOverrideRubyIsEnabled = value
                    }
                }
            })
            section
            <<< TextRow("OverrideRubyTextRow") { (row) in
                row.title = NSLocalizedString("SettingTableViewController_EditNotRubyStringTitle", comment:"非ルビ文字")
                row.cell.textLabel?.numberOfLines = 0
                row.hidden = .function(["OverrideRubySwitchRow"], { form -> Bool in
                    let row: RowOf<Bool>! = form.rowBy(tag: "OverrideRubySwitchRow")
                    return row.value ?? false == false
                })
                row.cell.textField.borderStyle = .roundedRect
                RealmUtil.RealmBlock { (realm) -> Void in
                    row.value = ""
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.notRubyCharactorStringArray
                }
            }.onChange({ textRow in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = textRow.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.notRubyCharactorStringArray = value
                    }
                }
            })
            section
            <<< SwitchRow("DisableNarouRubyRow") { (row) in
                row.title = NSLocalizedString("SettingTableViewController_DisableNarouRuby", comment:"ことせかい 由来のルビ表記のみを対象とする")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                row.hidden = .function(["OverrideRubySwitchRow"], { form -> Bool in
                    let row: RowOf<Bool>! = form.rowBy(tag: "OverrideRubySwitchRow")
                    return row.value ?? false == false
                })
                row.value = false
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isDisableNarouRuby
                }
            }.onChange({ row in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isDisableNarouRuby = value
                    }
                }
            })
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingTableViewController_IgnoreURISpeechIsEnabled", comment: "URIを読み上げないようにする")
                row.cell.textLabel?.numberOfLines = 0
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isIgnoreURIStringSpeechEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isIgnoreURIStringSpeechEnabled = value
                    }
                }
            })


            #if false
            /* AVSpeechSynthesizer を開放するとメモリ解放できそうなので必要なくなりました
            section
            <<< SwitchRow("isDisableWillSpeakRange") { (row) in
                row.title = NSLocalizedString("SettingTableViewController_isDisableWillSpeakRange", comment:"読み上げ位置表示しないようにする(iOS 16.3 から発生しているメモリリーク問題に対する対策になります)")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .footnote)
                row.value = NovelSpeakerUtility.GetIsDisableWillSpeakRange()
            }.onChange({ row in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let value = row.value else { return }
                    NovelSpeakerUtility.SetIsDisableWillSpeakRange(isDisable: value)
                    StorySpeaker.shared.UpdateMoreSplitMinimumLetterCount()
                    StorySpeaker.shared.ChangeSpeakerWillSpeakRangeType()
                }
            })
            section
            <<< AlertRow<Int>("MoreSplitTargetsMinimumCount") { (row) in
                row.cellStyle = .subtitle
                row.title = NSLocalizedString("SettingTableViewController_MoreSplitTargetsMinimumCount", comment:"一息で読み上げる範囲が長くなる場合にテキトーな範囲で区切る時に区切られなくなる最小の文字数(iOS 16.3 から発生しているメモリリーク問題に対する対策になります)")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .footnote)
                row.options = [1, 25, 50, 100, 200, 9999999]
                row.value = NovelSpeakerUtility.GetMoreSplitTargetsMinimumCount()
                row.hidden = .function(["isDisableWillSpeakRange"], { form -> Bool in
                    let row: RowOf<Bool>! = form.rowBy(tag: "isDisableWillSpeakRange")
                    return row.value ?? false == false
                })
            }.onChange({ row in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let value = row.value else { return }
                    NovelSpeakerUtility.SetMoreSplitTargetsMinimumCount(newValue: value)
                    StorySpeaker.shared.UpdateMoreSplitMinimumLetterCount()
                    StorySpeaker.shared.ChangeSpeakerWillSpeakRangeType()
                }
            })
            */
            #endif
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_NovelImport", comment: "小説の取り込み・追加"))
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_CreateNewUserText", comment:"新規自作本の追加")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                self.CreateNewUserText()
            })
            section
            <<< ButtonRow() { row in
                row.title = NSLocalizedString("SettingsViewController_ImportOuterFile", comment: "ファイルの取り込み")
            }.onCellSelection({ cell, row in
                /*
                let picker = UIDocumentBrowserViewController(forOpening: [
                    UTType.plainText,
                    UTType.pdf,
                    UTType.rtf,
                    UTType.rtfd,
                    //UTType.html,
                    //UTType.folder,
                    //UTType.epub,
                ])
                picker.allowsPickingMultipleItems = false
                picker.allowsDocumentCreation = false
                */
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: [
                    IrodoriVoiceAssetStore.archiveContentType,
                    NovelSpeakerUtility.backupArchiveContentType,
                    NovelSpeakerUtility.legacyBackupArchiveContentType,
                    UTType.plainText,
                    UTType.pdf,
                    UTType.rtf,
                    UTType.rtfd,
                    UTType.url,
                    UTType.html,
                ], asCopy: false)
                picker.allowsMultipleSelection = false
                picker.shouldShowFileExtensions = true
                picker.title = NSLocalizedString("SettingsViewController_UIDocumentPickerViewTitle", comment: "ことせかい へ取り込むファイルを指定してください")
                
                picker.delegate = self
                self.navigationController?.present(picker, animated: true,  completion: nil)
            })
        #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow() { (row) in
                row.title = NSLocalizedString("SettingTableViewController_BackgroundFetch", comment:"小説の自動更新")
                RealmUtil.RealmBlock { (realm) -> Void in
                    row.value = RealmGlobalState.GetInstanceWith(realm: realm)?.isBackgroundNovelFetchEnabled ?? false
                }
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ row in
                guard let judge = row.value else { return }
                if judge {
                    NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("SettingTableViewController_ConfirmEnableBackgroundFetch_title", comment:"確認"))
                        .label(text: NSLocalizedString("SettingtableViewController_ConfirmEnableBackgroundFetch", comment:"この設定を有効にすると、ことせかい を使用していない時等に小説の更新を確認するようになるため、ネットワーク通信が発生するようになります。よろしいですか？"))
                        .addButton(title: NSLocalizedString("Cancel_button", comment: "cancel"), callback: { dialog in
                            row.value = false
                            row.updateCell()
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true, completion: nil)
                            }
                        })
                        .addButton(title: NSLocalizedString("OK_button", comment:"OK"), callback: {dialog in
                            NiftyUtility.RegisterUserNotification()
                            RealmUtil.RealmBlock { (realm) -> Void in
                                if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                                        globalState.isBackgroundNovelFetchEnabled = true
                                    }
                                    NovelDownloadQueue.shared.StartBackgroundFetchIfNeeded()
                                }
                            }
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true)
                            }
                        })
                        .build().show()
                }else{
                    RealmUtil.RealmBlock { (realm) -> Void in
                        if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                            RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                                globalState.isBackgroundNovelFetchEnabled = false
                            }
                            NovelDownloadQueue.shared.StartBackgroundFetchIfNeeded()
                        }
                    }
                }
            })
        #endif
            section
            <<< SwitchRow("isDisallowsCellularAccess") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsDisallowsCellularAccess", comment: "携帯電話網ではダウンロードしないようにする")
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.IsDisallowsCellularAccess
                }
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.IsDisallowsCellularAccess = value
                    }
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_AutoSplitStringSetting", comment:"テキスト分割文字列の設定(1ページのみの文章を読み込もうとした時に、特定の文字列で分割して読み込むための設定)")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = AutoSplitStringSettingViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_NovelImportSetting_Title", comment: "Webサイト毎の取り込み対象を指定する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                // 最優先SiteInfo(ローカル保存分)も含めるため effectiveSiteInfoArrayArray を使う(先頭=最優先)。
                // 重複除去は id で行い uniquingKeysWith は先頭優先なので、同 id のローカル版がシート版より優先される。
                let siteInfoArrayArray = StoryHtmlDecoder.shared.effectiveSiteInfoArrayArray.flatMap { $0 }
                let siteInfoArray = siteInfoArrayArray.filter{
                    $0.pageElementDict.count > 1
                }
                let uniqueSiteInfoArray = Dictionary(siteInfoArray.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.map { $0 }
                let swiftUIView = RealmUtil.RealmBlock { realm in
                    return NovelImportSettingSwiftUIView(sites: uniqueSiteInfoArray, realmConfiguration: realm.configuration).environment(\.realmConfiguration, realm.configuration)
                }
                let hostingController = UIHostingController(rootView: swiftUIView)
                self.navigationController?.pushViewController(hostingController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_ScreenAndControl", comment: "画面の見え方と操作"))
        #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow("OnlyDisplayAddSpeechModSettingsRow"){ row in
                row.title = NSLocalizedString("SettingTableViewController_OnlyDisplayAddSpeechModSettings", comment: "本文中の長押しメニューを読み替え辞書へ登録のみにする")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isMenuItemIsAddNovelSpeakerItemsOnly
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isMenuItemIsAddNovelSpeakerItemsOnly = value
                    }
                }
            })
            section
        <<< MultipleSelectorRow<String>("menuItemsNotRemovedRow") { row in
            row.title = NSLocalizedString("SettingTableViewController_menuItemsNotRemoved", comment: "残される長押しメニュー項目")
            row.selectorTitle = NSLocalizedString("SettingTableViewController_menuItemsNotRemoved", comment: "残される長押しメニュー項目")
            row.hidden = .function(["OnlyDisplayAddSpeechModSettingsRow"], { form -> Bool in
                guard let row = form.rowBy(tag: "OnlyDisplayAddSpeechModSettingsRow") as? RowOf<Bool> else { return true }
                return row.value ?? false == false
            })
            // iOS 16 以降はメニューのツリーを走査して選別できるようになったので、
            // 「残せる項目」を実測できた分だけ全部並べる(MenuItemsNotRemovedType.allCases)。
            row.options = MenuItemsNotRemovedType.allCases.map({ $0.localizedString() })
            row.cell.textLabel?.numberOfLines = 0
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                let newValue = globalState.menuItemsNotRemoved.map({
                    guard let type = MenuItemsNotRemovedType(rawValue: $0) else { return "-" }
                    return type.localizedString()
                })
                row.value = Set(newValue)
            }
        }.onChange({ (row) in
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let value = row.value, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                    globalState.menuItemsNotRemoved.removeAll()
                    for typeName in value {
                        if let type = MenuItemsNotRemovedType.convertFromLocalizedString(localizedString: typeName) {
                            globalState.menuItemsNotRemoved.append(type.rawValue)
                        }
                    }
                    realm.add(globalState, update: .modified)
                }
            }
        }).onPresent { from, to in
            // 項目数が多いのでメニューのまとまりごとにセクション分けして表示する
            to.sectionKeyForValue = { optionName in
                return MenuItemsNotRemovedType.convertFromLocalizedString(localizedString: optionName)?.sectionKey ?? "9"
            }
            to.sectionHeaderTitleForKey = { sectionKey in
                return MenuItemsNotRemovedType.sectionTitle(forSectionKey: sectionKey)
            }
            to.navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: from, action: #selector(self.multipleSelectorDone(_:)))
        }

        #endif
            #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow("isEnableSwipeOnStoryView") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsEnableSwipeOnStoryView", comment: "小説本文画面での左右スワイプでページめくりができるようにする")
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isEnableSwipeOnStoryView
                }
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.globalDataNotificationToken]) { (realm) in
                        globalState.isEnableSwipeOnStoryView = value
                    }
                }
            })
            #endif
            section
            <<< LabelRow("ScrollFollowSuspendSecondLabelRow") { row in
                row.title = NSLocalizedString("SettingsViewController_ScrollFollowSuspendSecond", comment: "本文を自分でスクロールした時に発話位置への自動スクロールを止める秒数")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.selectionStyle = .none
            }
            <<< SliderRow("ScrollFollowSuspendSecondSliderRow") { row in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = Float(globalState.scrollFollowSuspendSecond)
                }
                row.cell.slider.minimumValue = 0
                row.cell.slider.maximumValue = Float(RealmGlobalState.scrollFollowSuspendSecondMax)
                row.cell.textLabel?.numberOfLines = 0
                row.shouldHideValue = false
                row.steps = UInt(RealmGlobalState.scrollFollowSuspendSecondMax)
                row.displayValueFor = { (value:Float?) -> String? in
                    guard let value = value else { return "" }
                    if Int(value.rounded()) <= 0 {
                        return NSLocalizedString("SettingsViewController_ScrollFollowSuspendSecond_Disabled", comment: "使わない")
                    }
                    return String(format: NSLocalizedString("SettingsViewController_ScrollFollowSuspendSecond_ValueFormat", comment: "%d秒"), Int(value.rounded()))
                }
                // SliderCell は タイトル・スライダ・値ラベル を横一列に並べるため、
                // 長いタイトルを row.title に持たせるとスライダの幅がほとんど無くなってしまう。
                // そのため、タイトルは直前の LabelRow 側に表示させて、
                // ここでは title を設定せずにスライダを幅いっぱいに広げる。
                row.cell.slider.accessibilityLabel = NSLocalizedString("SettingsViewController_ScrollFollowSuspendSecond", comment: "本文を自分でスクロールした時に発話位置への自動スクロールを止める秒数")
            }.onChange({ (row) in
                guard let value = row.value else { return }
                let newValue = min(RealmGlobalState.scrollFollowSuspendSecondMax, max(0, Int(value.rounded())))
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.scrollFollowSuspendSecond != newValue else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.globalDataNotificationToken]) { (realm) in
                        globalState.scrollFollowSuspendSecond = newValue
                    }
                }
            }).cellUpdate { cell, row in
                cell.slider.translatesAutoresizingMaskIntoConstraints = false
                cell.valueLabel.translatesAutoresizingMaskIntoConstraints = false
                // 値ラベル側が伸びてスライダを圧迫しないようにしておく
                cell.valueLabel.setContentHuggingPriority(UILayoutPriority(750), for: .horizontal)

                // 既に制約が追加されているか identifier でチェック
                let sliderConstraintID = "ScrollFollowSuspendSecondSliderMinWidth"
                if !cell.slider.constraints.contains(where: { $0.identifier == sliderConstraintID }) {
                    let c = cell.slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 120)
                    c.identifier = sliderConstraintID
                    c.priority = .required
                    c.isActive = true
                }

                let valueConstraintID = "ScrollFollowSuspendSecondValueMinWidth"
                if !cell.valueLabel.constraints.contains(where: { $0.identifier == valueConstraintID }) {
                    let c = cell.valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 72)
                    c.identifier = valueConstraintID
                    c.priority = .required
                    c.isActive = true
                }

                // SliderCell は縦方向に centerY しか指定していないため、
                // タイトルが無い状態だと行の高さが決まらなくなる。高さの下限を与えておく。
                let verticalConstraintID = "ScrollFollowSuspendSecondSliderVerticalMargin"
                if !cell.contentView.constraints.contains(where: { $0.identifier == verticalConstraintID }) {
                    let top = cell.slider.topAnchor.constraint(greaterThanOrEqualTo: cell.contentView.topAnchor, constant: 8)
                    top.identifier = verticalConstraintID
                    top.priority = UILayoutPriority(999)
                    top.isActive = true
                    let bottom = cell.contentView.bottomAnchor.constraint(greaterThanOrEqualTo: cell.slider.bottomAnchor, constant: 8)
                    bottom.identifier = verticalConstraintID
                    bottom.priority = UILayoutPriority(999)
                    bottom.isActive = true
                }
            }

            // ipad only feature.
            if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .pad {
                section
                <<< SwitchRow("isNeedoverrideTabBarTraitsRow") { (row) in
                    row.title = NSLocalizedString("SettingTableViewController_overrideTabBarTraitsRow", comment:"タブの表示を画面下部にする(非推奨です。また、アプリ再起動後に適用されます)")
                    row.cell.textLabel?.numberOfLines = 0
                    row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                    row.value = NovelSpeakerUtility.IsNeedOverrideTabBarTraits()
                }.onChange({ row in
                    if let value = row.value {
                        NovelSpeakerUtility.SetIsNeedOverrideTabBarTraits(IsNeed: value)
                    }
                })
            }

            if UIDevice.current.userInterfaceIdiom == .phone {
                section
                <<< SwitchRow("isSupportAutoRotateRow") { (row) in
                    row.title = NSLocalizedString("SettingTableViewController_isSupportAutoRotate", comment:"画面の回転に追従する")
                    row.cell.textLabel?.numberOfLines = 0
                    //row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                    row.value = NovelSpeakerUtility.supportRotationMask == UIInterfaceOrientationMask.all
                }.onChange({ row in
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard let value = row.value else { return }
                        switch value {
                            case true:
                                NovelSpeakerUtility.supportRotationMask = UIInterfaceOrientationMask.all
                            case false:
                                NovelSpeakerUtility.supportRotationMask = UIInterfaceOrientationMask.portrait
                        }
                    }
                })
            }
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_DuringSpeech", comment: "読み上げ中の動き"))
        #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow(){ row in
                row.title = NSLocalizedString("SettingTableViewController_ShortSkipIsEnabled", comment: "コントロールセンターの前後の章(トラック)への移動ボタンを、少し前/少し後の文への移動にする")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isShortSkipEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isShortSkipEnabled = value
                    }
                }
            })
        #endif
        #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingTableViewController_PlaybackDurationIsEnabled", comment: "コントロールセンターの再生時間ゲージを有効にする(表示される時間は概算で、正確な値にはなりません)")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isPlaybackDurationEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isPlaybackDurationEnabled = value
                    }
                }
            })
        #endif
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingTableViewController_PageTurningSoundIsEnabled", comment: "ページめくり時に音を鳴らす")
                row.cell.textLabel?.numberOfLines = 0
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isPageTurningSoundEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isPageTurningSoundEnabled = value
                    }
                }
            })
            #if targetEnvironment(macCatalyst)
            let repeatTypeRow = PushRow<String>("RepeatTypeSelectRow")
            ConfigureCatalystSingleSelectionPushRow(repeatTypeRow)
            #else
            let repeatTypeRow = AlertRow<String>("RepeatTypeSelectRow")
            #endif
            repeatTypeRow.title = NSLocalizedString("SettingTableViewController_RepeatTypeTitle", comment:"繰り返し再生")
            repeatTypeRow.selectorTitle = NSLocalizedString("SettingTableViewController_RepeatTypeTitle", comment:"繰り返し再生")
            repeatTypeRow.options = NovelSpeakerUtility.GetAllRepeatSpeechType().map({NovelSpeakerUtility.RepeatSpeechTypeToString(type: $0) ?? ""})
            repeatTypeRow.value = NovelSpeakerUtility.RepeatSpeechTypeToString(type: .NoRepeat)
            repeatTypeRow.cell.textLabel?.numberOfLines = 0
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                let type = globalState.repeatSpeechType
                if let typeString = NovelSpeakerUtility.RepeatSpeechTypeToString(type: type) {
                    repeatTypeRow.value = typeString
                }
            }
            repeatTypeRow.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let typeString = row.value, let type = NovelSpeakerUtility.RepeatSpeechStringToType(typeString: typeString) else { return }
                    if type == .GoToNextSameFolderdNovel || type == .GoToNextSelectedFolderdNovel, let folderArray = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Folder), folderArray.count <= 0, let typeString = NovelSpeakerUtility.RepeatSpeechTypeToString(type: globalState.repeatSpeechType) {
                        DispatchQueue.main.async {
                            row.value = typeString
                            row.updateCell()
                            NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("SettingsViewController_RepeatTypeGoToNextSameFolderdNovel_NoFolderFoundWarning", comment: "フォルダが一つも作成されていないようです。フォルダを作成されていないとこの設定は利用できません。\nフォルダを作成するには、本棚タブで小説を開いて右上にある「詳細」ボタンを押した後に出てくる小説の詳細画面から「フォルダへ分類」を選択してフォルダを追加してください。"))
                        }
                        return
                    }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.repeatSpeechType = type
                    }
                }
            })
            section <<< repeatTypeRow
            #if targetEnvironment(macCatalyst)
            let repeatLoopTypeRow = PushRow<String>("RepeatLoopTypeSelectRow")
            ConfigureCatalystSingleSelectionPushRow(repeatLoopTypeRow)
            #else
            let repeatLoopTypeRow = AlertRow<String>("RepeatLoopTypeSelectRow")
            #endif
            repeatLoopTypeRow.cellStyle = .subtitle
            repeatLoopTypeRow.title = NSLocalizedString("SettingTableViewController_RepeatLoopTypeTitle", comment:"次の小説の選択方式")
            repeatLoopTypeRow.selectorTitle = NSLocalizedString("SettingTableViewController_RepeatLoopTypeTitle", comment:"次の小説の選択方式")
            repeatLoopTypeRow.options = NovelSpeakerUtility.GetAllRepeatSpeechLoopType().map({NovelSpeakerUtility.RepeatSpeechLoopTypeToString(type: $0) ?? ""})
            repeatLoopTypeRow.value = NovelSpeakerUtility.RepeatSpeechLoopTypeToString(type: .normal)
            repeatLoopTypeRow.cell.textLabel?.numberOfLines = 0
            repeatLoopTypeRow.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
            repeatLoopTypeRow.hidden = .function(["RepeatTypeSelectRow"], { form -> Bool in
                let row: RowOf<String>! = form.rowBy(tag: "RepeatTypeSelectRow")
                let repeatSpeechType = NovelSpeakerUtility.RepeatSpeechStringToType(typeString: row.value ?? "") ?? RepeatSpeechType.NoRepeat
                return NovelSpeakerUtility.GetAllRepeatSpeechLoopTargetRepeatSpeechType().contains(repeatSpeechType) == false
            })
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                let type = globalState.repeatSpeechLoopType
                if let typeString = NovelSpeakerUtility.RepeatSpeechLoopTypeToString(type: type) {
                    repeatLoopTypeRow.value = typeString
                }
            }
            repeatLoopTypeRow.onChange({ (row) in
                // iPhone SE (1) だと表示領域が足りないので .subtitle にした方が良さそうだけど、値が左側に表示される事になるので一覧性が落ちるのよね
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let typeString = row.value, let type = NovelSpeakerUtility.RepeatSpeechLoopStringToType(typeString: typeString) else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.repeatSpeechLoopType = type
                    }
                }
            })
            section <<< repeatLoopTypeRow
            section
            <<< SwitchRow("isAnnounceAtRepatSpeechTimeSwitchRow") { row in
                row.title = NSLocalizedString("SettingTableViewController_isAnnounceAtRepatSpeechTimeTitle", comment: "読み上げ停止後に再開する場合にその旨をアナウンスする")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith( realm: realm) else { return }
                    row.value = globalState.isAnnounceAtRepatSpeechTime
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isAnnounceAtRepatSpeechTime = value
                    }
                }
            })
        #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow("MixWithOthersSwitchRow") { row in
                row.title = NSLocalizedString("SettingTableViewController_MixWithOthersIsEnabled", comment: "他のアプリで音楽が鳴っても止まらないように努力する(イヤホンやコントロールセンターからの操作を受け付けなくなります)")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith( realm: realm) else { return }
                    row.value = globalState.isMixWithOthersEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isMixWithOthersEnabled = value
                    }
                }
            })
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingTableViewController_DuckOthersIsEnabled", comment: "他のアプリの音を小さくする")
                row.cell.textLabel?.numberOfLines = 0
                row.hidden = .function(["MixWithOthersSwitchRow"], { form -> Bool in
                    let row: RowOf<Bool>! = form.rowBy(tag: "MixWithOthersSwitchRow")
                    return row.value ?? false == false
                })
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isDuckOthersEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isDuckOthersEnabled = value
                    }
                }
            })
        #endif
            section
            <<< CountDownInlineRow() { (row) in
                row.title = NSLocalizedString("SettingTableViewController_MaxSpeechTime", comment:"最大連続再生時間")
                row.minuteInterval = 1
                RealmUtil.RealmBlock { (realm) -> Void in
                    var dateComponents = DateComponents()
                    if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                        dateComponents.hour = (globalState.maxSpeechTimeInSec / 60 / 60) % 24
                        dateComponents.minute = (globalState.maxSpeechTimeInSec / 60) % 60
                        dateComponents.timeZone = NSTimeZone.system
                    }else{
                        dateComponents.hour = 23
                        dateComponents.minute = 59
                        dateComponents.timeZone = NSTimeZone.system
                    }
                    row.value = NSCalendar.current.date(from: dateComponents)
                }
            }.onChange({ (row) in
                guard let value = row.value else { return }
                let calender = Calendar.current
                let hour = calender.component(.hour, from: value)
                let minute = calender.component(.minute, from: value)
                let timeInterval = hour * 60 * 60 + minute * 60
                //print("value: \(value.description), timeInterval: \(timeInterval)")
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), globalState.maxSpeechTimeInSec != timeInterval else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.maxSpeechTimeInSec = timeInterval
                    }
                }
            })
            #if !targetEnvironment(macCatalyst)
            section
            <<< SwitchRow("isNeedDisableIdleTimerWhenSpeechTimeRow") { (row) in
                row.title = NSLocalizedString("SettingTableViewController_isNeedDisableIdleTimerWhenSpeechTime", comment:"読み上げ中はスリープモードに入らないようにする")
                row.cell.textLabel?.numberOfLines = 0
                //row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                row.value = false
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isNeedDisableIdleTimerWhenSpeechTime
                }
            }.onChange({ row in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isNeedDisableIdleTimerWhenSpeechTime = value
                    }
                }
            })
            #endif

            section
            <<< SwitchRow() {
                $0.title = NSLocalizedString("SettingTableViewController_IsCarPlayModeToVoicePrompt", comment: "CarPlay接続時に発話モードを変える(発話モード変更時は一部の機能が制限されます)")
                $0.cell.textLabel?.numberOfLines = 0
                $0.value = NovelSpeakerUtility.IsCarPlayModeToVoicePrompt()
            }.onChange({ row in
                if let value = row.value {
                    NovelSpeakerUtility.SetIsCarPlayModeToVoicePrompt(IsCarPlayModeToVoicePrompt: value)
                }
            })
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_Bookshelf", comment: "本棚"))
            section
            <<< SwitchRow("IsOpenRecentBookInStartTime") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsOpenRecentBookInStartTime", comment: "起動時に前回開いていた小説を開く")
                row.cell.textLabel?.numberOfLines = 0
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isOpenRecentNovelInStartTime
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith( realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isOpenRecentNovelInStartTime = value
                    }
                }
            })
            section
            <<< SwitchRow("isNeedConfirmDeleteBook") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsNeedConfirmDeleteBook", comment: "小説を削除する時に確認する")
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.IsNeedConfirmDeleteBook
                }
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.globalDataNotificationToken]) { (realm) in
                        globalState.IsNeedConfirmDeleteBook = value
                    }
                }
            })
            section
            <<< SwitchRow("isDeleteBlockOnBookshelfTreeView") { row in
                row.title = NSLocalizedString(
                    "SettingTableViewController_IsDeleteBlockOnBookshelfTreeView",
                    comment: "本棚画面でスワイプや「編集」から小説を削除できないようにする(これがONの場合でも、削除したい場合は小説の複数選択画面から行うことができます)"
                )
                row.hidden = .function(["isNeedConfirmDeleteBook"], { form -> Bool in
                    let row: RowOf<Bool>! = form.rowBy(tag: "isNeedConfirmDeleteBook")
                    return row.value ?? false == false
                })
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    let isDeleteBlockOnBookshelfTreeView = RealmGlobalState.GetInstanceWith(realm: realm)?.isDeleteBlockOnBookshelfTreeView ?? false
                    row.value = isDeleteBlockOnBookshelfTreeView
                }
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    let prevState = globalState.isDeleteBlockOnBookshelfTreeView
                    RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.globalDataNotificationToken]) { (realm) in
                        globalState.isDeleteBlockOnBookshelfTreeView = value
                    }
                    if prevState != value {
                        BookShelfTreeViewController.RefreshBookshelf()
                    }
                }
            })
            section
            <<< ButtonRow() { (row) in
                row.title = NSLocalizedString("SettingsViewController_ManageFolderOrderButton", comment: "自作フォルダを編集する")
                row.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                let nextViewController = NovelFolderManageTableViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() { (row) in
                row.title = NSLocalizedString("SettingsViewController_ManageNovelLikeOrderButton", comment: "お気に入り順を編集する")
                row.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                let nextViewController = NovelLikeOrderSettingViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< SwitchRow(){ row in
                row.title = NSLocalizedString("SettingTableViewController_DisplayBookmarkPositionOnBookshelf", comment: "本棚に栞の現在位置ゲージを表示する")
                row.cell.textLabel?.numberOfLines = 0
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isReadingProgressDisplayEnabled
                }
            }.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let value = row.value else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.isReadingProgressDisplayEnabled = value
                    }
                }
            })
            #if targetEnvironment(macCatalyst)
            let likeButtonDialogTypeRow = PushRow<String>("likeButtonDialogTypeRow")
            ConfigureCatalystSingleSelectionPushRow(likeButtonDialogTypeRow)
            #else
            let likeButtonDialogTypeRow = AlertRow<String>("likeButtonDialogTypeRow")
            #endif
            likeButtonDialogTypeRow.title = NSLocalizedString("SettingTableViewController_likeButtonDialogType", comment:"本棚でお気に入りボタンを押した時の動作")
            likeButtonDialogTypeRow.selectorTitle = NSLocalizedString("SettingTableViewController_likeButtonDialogType", comment:"本棚でお気に入りボタンを押した時の動作")
            likeButtonDialogTypeRow.options = NovelSpeakerUtility.GetAllLikeButtonDialogType().map({NovelSpeakerUtility.RepeatLikeButtonDialogTypeToString(type: $0)})
            likeButtonDialogTypeRow.value = NovelSpeakerUtility.RepeatLikeButtonDialogTypeToString(type: .noDialog)
            likeButtonDialogTypeRow.cell.textLabel?.numberOfLines = 0
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let type = LikeButtonDialogType(rawValue: globalState.likeButtonDialogType) else { return }
                likeButtonDialogTypeRow.value = NovelSpeakerUtility.RepeatLikeButtonDialogTypeToString(type: type)
            }
            likeButtonDialogTypeRow.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let typeString = row.value, let type = NovelSpeakerUtility.LikeButtonDialogTypeStringToType(typeString: typeString) else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        globalState.likeButtonDialogType = type.rawValue
                    }
                }
            })
            section <<< likeButtonDialogTypeRow
            form +++ section
            section = Section("iCloud")
            section
            <<< SwitchRow("IsUseiCloud") {
                $0.title = NSLocalizedString("SettingsViewController_IsUseiCloud_Title", comment: "iCloud 同期を使用する")
                $0.value = RealmUtil.IsUseCloudRealm()
                $0.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                guard let value = row.value else { return }
                if value == true {
                    if !RealmUtil.IsUseCloudRealm() {
                        self.ConifirmiCloudEnable()
                    }
                }else{
                    if RealmUtil.IsUseCloudRealm() {
                        self.ConifirmiCloudDisable()
                    }
                }
            })
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_Section_Buttons", comment: "画面のボタン"))
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SpeechViewButtonSettingsViewController_Title", comment: "小説本文画面の右上に表示されるボタン群の設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = SpeechViewButtonSettingsViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SpeechViewBottomButtonSettingsViewController_Title", comment: "小説本文画面の下部に表示するボタン群の設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = SpeechViewBottomButtonSettingsViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("BookshelfViewButtonSettingsViewController_Title", comment: "本棚画面の右上に表示されるボタン群の設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = BookshelfViewButtonSettingsViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< SliderRow("BarButtonSpacingSliderRow") {
                $0.value = NovelSpeakerUtility.GetBarButtonItemSpacing()
                $0.cell.slider.minimumValue = 0
                $0.cell.slider.maximumValue = 32
                $0.cell.textLabel?.numberOfLines = 0
                $0.shouldHideValue = false
                $0.displayValueFor = { (value:Float?) -> String? in
                    guard let value = value else { return "" }
                    return String(format: "%.0f", value)
                }
                $0.steps = 16
                $0.title = NSLocalizedString("SettingsViewController_BarButtonSpacing", comment: "小説本文画面や本棚画面のボタン群の間隔")
            }.onChange({ (row) in
                if let value = row.value {
                    let prev = NovelSpeakerUtility.GetBarButtonItemSpacing()
                    let epsilon: Float = 0.00001
                    if abs(prev - value) < epsilon {
                        return
                    }
                    NovelSpeakerUtility.SetBarButtonItemSpacing(BarButtonItemSpacing: value)
                    NovelSpeakerNotificationTool.AnnounceBarButtonSpacingChanged()
                }
            }).cellUpdate { cell, row in
                cell.slider.translatesAutoresizingMaskIntoConstraints = false
                cell.valueLabel.translatesAutoresizingMaskIntoConstraints = false

                // 既に制約が追加されているか identifier でチェック
                let sliderConstraintID = "BarButtonSpacingSliderMinWidth"
                if !cell.slider.constraints.contains(where: { $0.identifier == sliderConstraintID }) {
                    let c = cell.slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
                    c.identifier = sliderConstraintID // IDを振る
                    c.priority = .required
                    c.isActive = true
                }

                let valueConstraintID = "BarButtonSpacingValueMinWidth"
                if !cell.valueLabel.constraints.contains(where: { $0.identifier == valueConstraintID }) {
                    let c = cell.valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32)
                    c.identifier = valueConstraintID
                    c.priority = .required
                    c.isActive = true
                }
            }
            form +++ section
            section = Section(NSLocalizedString("IrodoriUI_AudioSection", comment: ""))
            section.tag = "StorefrontBufferedAudio"
            section.hidden = Condition.function([], { _ in !SpeechLanguageEngineCatalog.offersGeneratedAudioSettings() })
            section <<< ButtonRow() {
                $0.title = NSLocalizedString("PreGeneratedAudio_Settings", comment: "")
                $0.cell.textLabel?.numberOfLines = 0
                $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: { PreGeneratedAudioSettingsViewController() }), onDismiss: nil)
            }
            if VoicevoxCore.isAvailableOnThisOS {
                section <<< ButtonRow() {
                    $0.title = NSLocalizedString("SettingsViewController_VoicevoxSettingsRowTitle", comment: "")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: { VoicevoxSettingsViewController() }), onDismiss: nil)
                }
            }
            #if !targetEnvironment(macCatalyst)
            if #available(iOS 16, *), IrodoriConfiguration.supported {
                section <<< ButtonRow() {
                    $0.title = NSLocalizedString("IrodoriSettings_Entry", comment: "")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: { UIHostingController(rootView: IrodoriSettingsView()) }), onDismiss: nil)
                }
            }
            #endif
            form +++ section
            do {
                let aiSection = Section("AI")
                aiSection.tag = "StorefrontAI"
                aiSection.hidden = Condition.function([], { _ in !StorefrontFeaturePolicy.allowsOptionalFeatures })
                aiSection <<< ButtonRow() {
                    $0.title = NSLocalizedString("IrodoriL10n_AI_connections", value: "AI connections", comment: "Irodori and AI interface")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.presentationMode = .show(controllerProvider: ControllerProvider.callback(builder: { UIHostingController(rootView: AIConnectionSettingsView()) }), onDismiss: nil)
                }
                aiSection <<< ButtonRow() {
                    $0.title=NSLocalizedString("IrodoriL10n_Choose_speech_settings_AI_may_assign_to_characters", value: "Choose speech settings AI may assign to characters", comment: "Irodori and AI interface");$0.cell.textLabel?.numberOfLines=0
                }.onCellSelection{[weak self] _,_ in self?.navigationController?.pushViewController(AIVoiceCandidateViewController(style:.insetGrouped),animated:true)}
                #if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
                if DeveloperAuthoredProfile.offersCreation {
                    aiSection <<< ButtonRow() {
                        $0.title = NSLocalizedString("AuthoredPreview_Entry", value: "Local dialogue preview (developer)", comment: "")
                    }.onCellSelection { [weak self] _,_ in
                        guard let self else { return }
                        DeveloperAuthoredLocalRoot.confirmCreation(from: self) { [weak self] result in
                            switch result {
                            case .success: self?.showAuthoredPreviewResult(NSLocalizedString("AuthoredPreview_Ready", value: "The test book is now in your bookshelf.", comment: ""))
                            case .failure(let error): self?.showAuthoredPreviewResult(error.localizedDescription)
                            }
                        }
                    }
                }
                #endif
                form +++ aiSection
            }
            section = Section(NSLocalizedString("SettingsViewController_Section_About", comment: "このアプリについて"))
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_GoToSupportSite", comment: "サポートサイトを開く")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellof, buttonRow) in
                if let url = URL(string: "https://limura.github.io/NovelSpeaker/") {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_GoToSupportSite_Q&A", comment: "サポートサイト内のQ&A(よくある質問とその答え)を開く")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellof, buttonRow) in
                if let url = URL(string: "https://limura.github.io/NovelSpeaker/QandA.html") {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_SendBugReport", comment: "不都合報告をmailで開発者に送る")
                $0.cell.textLabel?.numberOfLines = 0
                $0.presentationMode = .segueName(segueName: "BugReportViewSegue", onDismiss: nil)
            }
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_GoToReleaseLog", comment:"更新履歴")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = UpdateLogViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_RightNotation", comment:"権利表記")
                $0.presentationMode = .segueName(segueName: "CreditPageSegue", onDismiss: nil)
                $0.cell.textLabel?.numberOfLines = 0
            }
            // VOICEVOX のクレジット表記は「VOICEVOX」の設定の中にある。
            // ここ(権利表記の隣)にも出していたが、同じ物が2箇所にあると
            // どちらが本体か分からなくなるので、こちらは畳んだ。
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_About", comment: "ことせかい について")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellof, buttonRow) in
                NiftyUtility.EasyDialogBuilder(self)
                .label(text: NSLocalizedString("SettingTableViewController_About", comment: "ことせかい について"))
                .label(text: "Version: " + NiftyUtility.GetAppVersionString())
                    .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                        dialog.dismiss(animated: false, completion: nil)
                    })
                .build().show()
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_LICENSE", comment: "LICENSE")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCallof, buttonRow) in
                if let path = Bundle.main.path(forResource: "LICENSE", ofType: ".txt") {
                    do {
                        let license = try String(contentsOfFile: path)
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogBuilder(self)
                                .textView(content: license, heightMultiplier: 0.7)
                                .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                                    NovelSpeakerUtility.SetLicenseReaded(isRead: true)
                                    DispatchQueue.main.async {
                                        dialog.dismiss(animated: true)
                                    }
                                })
                                .build(isForMessageDialog: true).show()
                        }
                        return
                    }catch{
                        // nothing to do.
                    }
                }
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogBuilder(self)
                        .textView(content: NSLocalizedString("SettingTableViewController_LISENSE_file_can_not_read", comment: "LICENSE.txt を読み込めませんでした。ことせかい の GitHub 側の LICENSE.txt を参照してください。"), heightMultiplier: 0.7)
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true)
                            }
                        })
                        .build().show()
                }
            })
            section
            <<< ButtonRow() {
            $0.title = NSLocalizedString("SettingTableViewController_PrivacyPolicy", comment: "ことせかい のプライバシーポリシーを確認する")
            $0.cell.textLabel?.numberOfLines = 0
            $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
            }.onCellSelection({ (buttonCellOf, buttonRow) in
                if let privacyPolicyUrl = NovelSpeakerUtility.privacyPolicyURL {
                    func privacyPolycyLoadFailed(){
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogBuilder(self)
                            .textView(content: NSLocalizedString("SettingTableViewController_PrivacyPolicy_can_not_load", comment: "最新のプライバシーポリシーを読み込めませんでした。\nSafariでの表示を試みます。"), heightMultiplier: 0.6)
                            .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: true)
                                    UIApplication.shared.open(privacyPolicyUrl, options: [:], completionHandler: nil)
                                }
                            })
                            .build().show()
                        }
                    }
                    NiftyUtility.cashedHTTPGet(url: privacyPolicyUrl, delay: 60*60, successAction: { (data, encoding) in
                        if let currentPrivacyPolicy = String(data: data, encoding: encoding ?? .utf8) {
                            DispatchQueue.main.async {
                                NiftyUtility.EasyDialogBuilder(self)
                                .textView(content: currentPrivacyPolicy, heightMultiplier: 0.6)
                                .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { (dialog) in
                                    DispatchQueue.main.async {
                                        dialog.dismiss(animated: true)
                                    }
                                })
                                .build().show()
                            }
                        }else{
                            privacyPolycyLoadFailed()
                        }
                    }, failedAction: { (error) in
                        privacyPolycyLoadFailed()
                    })
                }
            })
            form +++ section
            section = Section(NSLocalizedString("SettingsViewController_DontUsallyUseSection_Title", comment: "普段は使わない物"))
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_GetNcodeDownloadURLScheme", comment:"バックアップ用データの生成")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                self.ShareNcodeListURLScheme()
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_RestoreBackupFromFiles", value: "Restore from a Backup File…", comment: "Settings action to pick a backup file")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] _, _ in
                self?.presentBackupFilePicker()
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_RemoteDataURLSetting", comment:"内部データ参照用URLの設定")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (buttonCellOf, button) in
                let nextViewController = RemoteDataURLSettingViewController()
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            #if !os(watchOS)
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SiteInfoEditor_SettingsButton", comment: "最優先SiteInfoを編集・追加")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] (buttonCellOf, button) in
                guard let self = self else { return }
                self.navigationController?.pushViewController(SiteInfoEditorEntryViewController(), animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            #endif
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_ClearSiteInfoCache", comment: "SiteInfoを読み直す")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                StoryHtmlDecoder.shared.ClearSiteInfo()
                StoryHtmlDecoder.shared.WaitLoadSiteInfoReady { errorString in
                    DispatchQueue.main.async {
                        if errorString != nil {
                            AppInformationLogger.AddLog(message: NSLocalizedString("SettingsViewController_ClearSiteInfoCache_SiteInfoLoadEnd_Failed", comment: "手動による SiteInfo の読込中にエラーが発生しています。"), isForDebug: false)
                        }else{
                            AppInformationLogger.AddLog(message: NSLocalizedString("SettingsViewController_ClearSiteInfoCache_SiteInfoLoadEnd", comment: "手動による SiteInfo の読み込みが終了しました。\n他にエラーメッセージが出ていなければ SiteInfo の読み込みは成功したと思われます。"), isForDebug: false)
                        }
                    }
                }
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogOneButton(
                        viewController: self,
                        title: nil,
                        message: NSLocalizedString("SettingsViewController_ClearSiteInfoCache_done", comment: "保存されている SiteInfo 情報を削除しました。"),
                        buttonTitle: nil,
                        buttonAction: nil)
                }
            })
            section
            <<< ButtonRow(){
                $0.title = NSLocalizedString("SettingsViewController_ClearWebSearchSiteInfoCache", comment: "Web検索タブの検索データを読み直す")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                NovelSearchViewController.SearchInfoCacheClear()
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogOneButton(
                        viewController: self,
                        title: nil,
                        message: NSLocalizedString("SettingsViewController_ClearWebSearchSiteInfoCache_done", comment: "Web検索タブに戻ると読み込み直すように設定しました。"),
                        buttonTitle: nil,
                        buttonAction: nil)
                }
            })
            section
            <<< ButtonRow(){
                $0.title = NSLocalizedString("SettingsViewController_ClearAllCookiesButton_Title", comment: "保存されている全てのCookieを削除する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogTwoButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_ClearAllCookiesDialog_Message", comment: "保存されている全てのCookieを削除しますか？\nWebサイト毎のログイン状態等が初期化されます。場合によっては小説のダウンロードができなくなる場合があります。"), button1Title: nil, button1Action: nil, button2Title: NSLocalizedString("SettingsViewController_ClearAllCookiesDialog_OKButton", comment: "削除する")) {
                        RealmUtil.Write { realm in
                            HTTPCookieSyncTool.ClearAllCookies(realm: realm)
                        }
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogOneButton(
                                viewController: self,
                                title: nil,
                                message: NSLocalizedString("SettingsViewController_ClearAllCookiesResult_Title", comment: "保存されている全てのCookieを削除しました"),
                                buttonTitle: nil,
                                buttonAction: nil)
                        }
                    }
                }
            })
            section <<< ButtonRow("RecoverCloudOperations") {
                $0.title = NSLocalizedString("CloudRecovery_Title", comment: "iCloudの処理を確認・再開する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] _, _ in
                self?.confirmRecoverCloudOperations()
            }).cellUpdate({ cell, _ in
                cell.accessibilityIdentifier = "RecoverCloudOperations"
            })
            section <<< ButtonRow("RemoveCloudSyncData") {
                $0.title = NSLocalizedString("CloudDataRemoval_Title", comment: "iCloud上のことせかいのデータを削除")
                $0.cell.accessibilityIdentifier = "RemoveCloudSyncData"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] _, _ in
                self?.confirmRemoveCloudSyncData()
            }).cellUpdate({ cell, _ in
                cell.accessibilityIdentifier = "RemoveCloudSyncData"
            })
            section
            <<< SwitchRow("IsDynamicNovelDownloadThrottleEnabled") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsDynamicNovelDownloadThrottleEnabled", comment: "端末が熱い場合などにダウンロードの並列数を減らす")
                row.cell.textLabel?.numberOfLines = 0
                RealmUtil.RealmBlock { realm in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isDynamicNovelDownloadThrottleEnabled
                }
            }.onChange({ row in
                guard let value = row.value else { return }
                RealmUtil.RealmBlock { realm in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { _ in
                        globalState.isDynamicNovelDownloadThrottleEnabled = value
                    }
                }
                NovelDownloadQueue.shared.ReloadThrottleSettings()
            })
            section
            <<< SliderRow("BaseMaxConcurrentNovelDownloadCount") { row in
                row.title = NSLocalizedString("SettingTableViewController_BaseMaxConcurrentNovelDownloadCount", comment: "最大の並列数(標準値は5)")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.slider.minimumValue = 1
                row.cell.slider.maximumValue = 10
                row.shouldHideValue = false
                row.displayValueFor = { (value:Float?) -> String? in
                    guard let value = value else { return "" }
                    return String(format: "%.0f", value)
                }
                row.steps = 9
                RealmUtil.RealmBlock { realm in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = Float(globalState.baseMaxConcurrentNovelDownloadCount)
                }
            }.onChange({ row in
                guard let value = row.value else { return }
                let intValue = min(10, max(1, Int(round(value))))
                RealmUtil.RealmBlock { realm in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { _ in
                        globalState.baseMaxConcurrentNovelDownloadCount = intValue
                    }
                }
                NovelDownloadQueue.shared.ReloadThrottleSettings()
            }).cellUpdate { cell, row in
                cell.slider.translatesAutoresizingMaskIntoConstraints = false
                cell.valueLabel.translatesAutoresizingMaskIntoConstraints = false

                // 既に制約が追加されているか identifier でチェック
                let sliderConstraintID = "BarButtonSpacingSliderMinWidth"
                if !cell.slider.constraints.contains(where: { $0.identifier == sliderConstraintID }) {
                    let c = cell.slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
                    c.identifier = sliderConstraintID // IDを振る
                    c.priority = .required
                    c.isActive = true
                }

                let valueConstraintID = "BarButtonSpacingValueMinWidth"
                if !cell.valueLabel.constraints.contains(where: { $0.identifier == valueConstraintID }) {
                    let c = cell.valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32)
                    c.identifier = valueConstraintID
                    c.priority = .required
                    c.isActive = true
                }
            }

            section <<< makeRequiredSettingsRepairRow()
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_AddDefaultCorrectionOfTheReading", comment:"標準の読みの修正を上書き追加")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                self.ConfirmAddDefaultSpeechModSetting()
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_RemoveDefaultSpeechModSettings", comment:"標準の読みの修正と同じものを読み替え辞書登録から削除")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogTwoButton(
                        viewController: self,
                        title: NSLocalizedString("SettingsViewController_RemoveDefaultSpeechModSettings_ConifirmTitle", comment: "確認"),
                        message: NSLocalizedString("SettingsViewController_RemoveDefaultSpeechModSettings_ConifirmMessage", comment: "読みの修正に登録されているもののうち、標準の読みの修正と同じものを削除します。よろしいですか？"),
                        button1Title: nil, // Cancel
                        button1Action: nil,
                        button2Title: nil, // OK
                        button2Action: {
                            NovelSpeakerUtility.RemoveAllDefaultSpeechModSettings()
                            DispatchQueue.main.async {
                                NiftyUtility.EasyDialogOneButton(
                                    viewController: self,
                                    title: nil,
                                    message: NSLocalizedString("SettingsViewController_RemoveDefaultSpeechModSettings_DeletedMessage", comment: "読みの修正に登録されているもののうち、標準の読みの修正と同じものを削除しました。"),
                                    buttonTitle: nil, // OK
                                    buttonAction: nil)
                            }
                    })
                }
            })
            form +++ section

            // デバッグ用の設定は、「ルビはルビだけ読む」のON/OFFを10回位繰り返すと出て来るようにしていて、
            // それらはこの下に記述されます
            section = Section("Debug") {
                $0.hidden = .function(["OverrideRubySwitchRow", "isDebugMenuAlreadyEnabledSwitchRow"], { form -> Bool in
                    return self.m_RubySwitchToggleHitCount < 10 && (NovelSpeakerUtility.isDebugMenuAlwaysEnabled == false)
                })
            }
        #if false
            section <<< ButtonRow() {row in
                row.title = "簡易発話を開始する(本番とは微妙に条件が変わります)"
                row.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ cell, row in
                StorySpeaker.shared.audioSessionInit(isActive: true)
                StorySpeaker.shared.AnnounceSpeech(text: "メロスは激怒した。必ず、かの 邪智暴虐の王を除かなければならぬと決意した。メロスには政治がわからぬ。メロスは、村の牧人である。")
            })

            var modeMap:[String:AVAudioSession.Mode] = [
                "default": AVAudioSession.Mode.default,
                "gameChat": AVAudioSession.Mode.gameChat,
                "videoChat": AVAudioSession.Mode.videoChat,
                "measurement": AVAudioSession.Mode.measurement,
                "moviePlayback": AVAudioSession.Mode.moviePlayback,
                "voiceChat": AVAudioSession.Mode.voiceChat,
                "spokenAudio": AVAudioSession.Mode.spokenAudio,
                "videoRecording": AVAudioSession.Mode.videoRecording,
                "voicePrompt": AVAudioSession.Mode.voicePrompt,
            ]
            if #available(iOS 26.0, *) {
                modeMap["shortFormVideo"] = AVAudioSession.Mode.shortFormVideo
            }
            #if targetEnvironment(macCatalyst)
            let audioSessionModeRow = PushRow<String>("AudioSessionModeSelectRow")
            ConfigureCatalystSingleSelectionPushRow(audioSessionModeRow)
            #else
            let audioSessionModeRow = AlertRow<String>("AudioSessionModeSelectRow")
            #endif
            audioSessionModeRow.cellStyle = .subtitle
            audioSessionModeRow.title = "Mode (初期値: default))"
            audioSessionModeRow.selectorTitle = "Mode"
            audioSessionModeRow.options = modeMap.keys.sorted()
            let currentMode = StorySpeaker.GetAudioSessionModeSetting()
            let currentModeKey = modeMap.filter({$0.value == currentMode}).first?.key ?? "default"
            audioSessionModeRow.value = currentModeKey
            audioSessionModeRow.cell.textLabel?.numberOfLines = 0
            audioSessionModeRow.onChange({ (row) in
                guard let mode = modeMap[row.value ?? "default"] else { return }
                StorySpeaker.SetAudioSessionModeSetting(mode: mode)
            })
            section <<< audioSessionModeRow
            let categoryMap:[String:AVAudioSession.Category] = [
                "ambient": AVAudioSession.Category.ambient,
                "soloAmbient": AVAudioSession.Category.soloAmbient,
                "playback": AVAudioSession.Category.playback,
                "record": AVAudioSession.Category.record,
                "playAndRecord": AVAudioSession.Category.playAndRecord,
                "multiRoute": AVAudioSession.Category.multiRoute,
            ]
            #if targetEnvironment(macCatalyst)
            let audioSessionCategoryRow = PushRow<String>("AudioSessionCategorySelectRow")
            ConfigureCatalystSingleSelectionPushRow(audioSessionCategoryRow)
            #else
            let audioSessionCategoryRow = AlertRow<String>("AudioSessionCategorySelectRow")
            #endif
            audioSessionCategoryRow.cellStyle = .subtitle
            audioSessionCategoryRow.title = "Category(初期値: playback))"
            audioSessionCategoryRow.selectorTitle = "Category"
            audioSessionCategoryRow.options = categoryMap.keys.sorted()
            let currentCategory = StorySpeaker.GetAudioSessionCategorySetting()
            let currentCategoryKey = categoryMap.filter({$0.value == currentCategory}).first?.key ?? "playback"
            audioSessionCategoryRow.value = currentCategoryKey
            audioSessionCategoryRow.cell.textLabel?.numberOfLines = 0
            audioSessionCategoryRow.onChange({ (row) in
                guard let category = categoryMap[row.value ?? ""] else {
                    return
                }
                StorySpeaker.SetAudioSessionCategorySetting(category: category)
            })
            section <<< audioSessionCategoryRow
        #endif
            #if targetEnvironment(macCatalyst)
            let viewTypeRow = PushRow<String>("ViewTypeSelectRow")
            ConfigureCatalystSingleSelectionPushRow(viewTypeRow)
            #else
            let viewTypeRow = AlertRow<String>("ViewTypeSelectRow")
            #endif
            viewTypeRow.cellStyle = .subtitle
            viewTypeRow.title = "小説本文画面の表示方式(実験的機能につき、この機能へのお問い合わせには返信致しません)"
            viewTypeRow.selectorTitle = "小説本文画面の表示方式"
            viewTypeRow.options = [
                RealmDisplaySetting.ViewType.normal.rawValue
                , RealmDisplaySetting.ViewType.webViewHorizontal.rawValue
                , RealmDisplaySetting.ViewType.webViewVertical.rawValue
                , RealmDisplaySetting.ViewType.webViewVertical2Column.rawValue
                , RealmDisplaySetting.ViewType.webViewOriginal.rawValue
            ]
            viewTypeRow.value = RealmDisplaySetting.ViewType.normal.rawValue
            viewTypeRow.cell.textLabel?.numberOfLines = 0
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let displaySetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) else { return }
                viewTypeRow.value = displaySetting.viewType.rawValue
            }
            viewTypeRow.onChange({ (row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let displaySetting = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm) else { return }
                    RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                        guard let value = row.value, let viewType = RealmDisplaySetting.ViewType(rawValue: value) else { return }
                        displaySetting.viewType = viewType
                    }
                }
            })
            section <<< viewTypeRow
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingTableViewController_IsEscapeAboutSpeechPositionDisplayBugOniOS12Enabled", comment: "iOS 12 で読み上げ中の読み上げ位置表示がおかしくなる場合への暫定的対応を適用する")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    row.value = globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled
                }
            }.onChange({ (row) in
                let judge = row.value
                if judge! {
                    NiftyUtility.EasyDialogBuilder(self)
                        .title(title: NSLocalizedString("SettingTableViewController_ConfirmEnableEscapeAboutSpeechPositionDisplayBugOniOS12_title", comment:"確認"))
                        .textView(content: NSLocalizedString("SettingtableViewController_ConfirmEnableEscapeAboutSpeechPositionDisplayBugOniOS12", comment:"この設定を有効にすると、読み上げ中の読み上げ位置表示がおかしくなる原因と思われる文字(多くは空白や改行などの表示されない文字です)について、\"α\"(アルファ)に読み替えるように設定することで回避するようになります。\nこの機能を実装した時点では、\"α\"(アルファ)は読み上げられない文字ですので概ね問題ない動作になると思われますが、将来的に iOS の音声合成エンジン側の変更により「アルファ」と読み上げられるようになる可能性があります。\nまた、この機能が必要となるのは iOS 12(以降) だと思われます。\n以上の事を理解した上でこの設定を有効にしますか？"), heightMultiplier: 0.6)
                        .addButton(title: NSLocalizedString("Cancel_button", comment: "cancel"), callback: { dialog in
                            row.value = false
                            row.updateCell()
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true, completion: nil)
                            }
                        })
                        .addButton(title: NSLocalizedString("OK_button", comment:"OK"), callback: {dialog in
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: true)
                            }
                            RealmUtil.RealmBlock { (realm) -> Void in
                                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                                RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                                    globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = true
                                }
                            }
                        })
                        .build().show()
                }else{
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                        RealmUtil.WriteWith(realm: realm, withoutNotifying:[self.globalDataNotificationToken]) { (realm) in
                            globalState.isEscapeAboutSpeechPositionDisplayBugOniOS12Enabled = false
                        }
                    }
                }
            })
            section
            <<< ButtonRow("PickRealmData") {
                $0.title = NSLocalizedString("SettingsViewController_PickRealmData_Title", comment: "内部データベースを取り出す")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ cell, row in
                guard let dataFileURL = RealmUtil.IsUseCloudRealm() ? RealmUtil.GetCloudRealmFilePath() : RealmUtil.GetLocalRealmFilePath() else {
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("SettingsViewController_PickRealmData_FailGetFilePath", comment: "内部データベースのファイルパスを入手できませんでした。"))
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.ShareToFile(dataFileURL: dataFileURL, fileName: "NovelSpeaker.realm")
                }
            })
            section
            <<< SwitchRow("OverrideForceSiteInfoReload") { row in
                row.title = NSLocalizedString("SettingTableViewController_ForceSiteInfoReload", comment:"SiteInfoを毎回読み直す")
                row.value = false
                row.cell.textLabel?.numberOfLines = 0
                row.value = RealmGlobalState.GetIsForceSiteInfoReloadIsEnabled()
            }.onChange({ row in
                guard let value = row.value else { return }
                RealmGlobalState.SetIsForceSiteInfoReloadIsEnabled(newValue: value)
            })
            section
            <<< SwitchRow() { row in
                row.title = NSLocalizedString("SettingsViewController_isNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialog", comment: "Web検索タブでの個々の検索結果ダイアログに「Web取込タブで開いて確認する」ボタンを追加する")
                row.cell.textLabel?.numberOfLines = 0
                row.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                row.value = NovelSpeakerUtility.isNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialog
            }.onChange({ row in
                guard let value = row.value else { return }
                NovelSpeakerUtility.isNeed_OpenInWebImportTab_ButtonOnNovelSearchTargetCheckDialog = value
            })
            if VoicevoxCore.isAvailableOnThisOS {
                section
                <<< SwitchRow("IsVoicevoxDiagnosticsVisible") { row in
                    row.title = NSLocalizedString("SettingsViewController_IsVoicevoxDiagnosticsVisible", comment: "VOICEVOX の読み上げの不調を「アプリ内エラーのお知らせ」に出す")
                    row.value = VoicevoxDiagnostics.isVisibleInAppInformation
                    row.cell.textLabel?.numberOfLines = 0
                    row.cell.accessibilityHint = NSLocalizedString("SettingsViewController_IsVoicevoxDiagnosticsVisible_Hint", comment: "読み上げが途切れたり止まったりした事を、デバッグログではなく「アプリ内エラーのお知らせ」に表示するようにします。普段は必要ありません。")
                }.onChange({ row in
                    guard let value = row.value else { return }
                    VoicevoxDiagnostics.isVisibleInAppInformation = value
                })
            }
            section
            <<< SwitchRow("IsInspectableWkWebView") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsInspectableWkWebView", comment:"WkWebViewをmacのSafariからInspectできるようにする。")
                row.value = NovelSpeakerUtility.IsInspectableWkWebview()
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ row in
                guard let value = row.value else { return }
                NovelSpeakerUtility.SetIsInspectableWkWebview(IsInspectable: value)
            })
            section
            <<< SwitchRow("IsDisplaySpeechModChange") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsDisplaySpeechModChange", comment:"小説本文画面で、読み替えが行われる文字の色を変える")
                row.value = NovelSpeakerUtility.IsDisplaySpeechModChange()
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ row in
                guard let value = row.value else { return }
                NovelSpeakerUtility.SetIsDisplaySpeechModChange(IsDisplay: value)
            })
            section
            <<< SwitchRow("IsNotClearToAboutBlankOnDownloadBrowserUrl") { row in
                row.title = NSLocalizedString("SettingTableViewController_IsNotClearToAboutBlankOnDownloadBrowserUrl", comment:"ダウンロード終了後に about:blank に移動させない")
                row.value = NovelSpeakerUtility.IsNotClearToAboutBlankOnDownloadBrowserUrl()
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ row in
                guard let value = row.value else { return }
                NovelSpeakerUtility.SetIsNotClearToAboutBlankOnDownloadBrowserUrl(IsDisplay: value)
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_WatchSessionDiagnostics", comment: "Apple Watch連携の診断情報")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    let report = WatchSessionCoordinator.shared.diagnosticsReport()
                    NiftyUtility.EasyDialogBuilder(self)
                        .textView(content: report, heightMultiplier: 0.6)
                        .addButton(title: NSLocalizedString("SettingsTableViewController_AppInformation_CopyLogButtonTitle", comment: "このログをコピーする")) { (dialog) in
                            UIPasteboard.general.setValue(report, forPasteboardType: "public.text")
                            DispatchQueue.main.async { dialog.dismiss(animated: true, completion: nil) }
                        }
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK")) { (dialog) in
                            DispatchQueue.main.async { dialog.dismiss(animated: true, completion: nil) }
                        }.build().show()
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_ShowDebugLog", comment:"デバッグログの表示")
                $0.presentationMode = .segueName(segueName: "debugLogViewSegue", onDismiss: nil)
                $0.cell.textLabel?.numberOfLines = 0
            }
            section
            <<< LabelRow() { (row) in
                row.title = NSLocalizedString("SettingsTableViewController_AppInformation_IncludedForDebug", comment: "アプリ内エラーのお知らせ(デバッグ用も含む)")
                row.cell.accessoryType = .disclosureIndicator
                row.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (butonCellof, buttonRow) in
                DispatchQueue.main.async {
                    let logText = AppInformationLogger.LoadLogString(isIncludeDebugLog: true)
                    NiftyUtility.EasyDialogBuilder(self)
                    .textView(content: logText, heightMultiplier: 0.6)
                        .addButton(title: NSLocalizedString("SettingsTableViewController_AppInformation_CopyLogButtonTitle", comment: "このログをコピーする")) { (dialog) in
                            let pasteBoard = UIPasteboard.general
                            pasteBoard.setValue(logText, forPasteboardType: "public.text")
                            DispatchQueue.main.async { dialog.dismiss(animated: true, completion: nil) }
                        }
                        .addButton(title: NSLocalizedString("SettingsTableViewController_AppInformation_ClearButtonTitle", comment: "今あるログを全て消す")) { (dialog) in
                            AppInformationLogger.ClearLogs()
                            DispatchQueue.main.async { dialog.dismiss(animated: true, completion: nil) }
                        }
                        .addButton(title: NSLocalizedString("OK_button", comment: "OK")) { (dialog) in
                            DispatchQueue.main.async { dialog.dismiss(animated: true, completion: nil) }
                        }.build().show()
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_AppInformation_IncludeForDebug_OutputByJSON", comment:"アプリ内エラーのお知らせをJSONで取り出す")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ cell, row in
                guard let logJSONString = AppInformationLogger.LoadLogObjectArrayAsJSON(isIncludeDebugLog: true) else {
                    return
                }
                DispatchQueue.main.async {
                    // UIActivityViewController を作成して表示
                    let activityViewController = UIActivityViewController(activityItems: [logJSONString], applicationActivities: nil)
                    
                    // iPad対応（Popover表示用）
                    if let popoverController = activityViewController.popoverPresentationController {
                        popoverController.sourceView = self.view
                        popoverController.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 0, height: 0)
                        popoverController.permittedArrowDirections = []
                    }
                    
                    // Activity View Controllerを表示
                    self.present(activityViewController, animated: true, completion: nil)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_iCloudPullWithRefreshiCloudStatus", comment: "iCloud上のデータを全て読み込み直す")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                if RealmUtil.IsUseCloudRealm() == false {
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_UploadAllDataToiCloud_iCloudNotEnabled_Message", comment: "iCloudを利用していません。"), buttonTitle: nil, buttonAction: nil)
                    }
                    return
                }
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogTwoButton(viewController: self, title: NSLocalizedString("SettingsViewController_iCloudPullWithRefreshiCloudStatus", comment: "iCloud上のデータを全て読み込み直す"), message: NSLocalizedString("SettingsViewController_iCloudPullWithRefreshiCloudStatus_Confirm_Message", comment: "iCloud上のデータを全て読み込み直しますか？\nこの操作を行うとiCloud上に保存されているデータを全て読み込み直す事になりますので、iCloud上に保存されているデータの量が多い場合はかなりの時間がかかる事になります。"), button1Title: nil, button1Action: nil, button2Title: nil) {
                        RealmObserverHandler.shared.AnnounceStopObservers()
                        RealmUtil.stopSyncEngine()
                        RealmUtil.ForceRemoveIceCreamDatabaseSyncTokens()
                        RealmObserverHandler.shared.AnnounceRestartObservers()
                        try! RealmUtil.EnableSyncEngine()
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_iCloudPullWithRefreshiCloudStatus_Starting_Message", comment: "iCloudのデータを読み込み直しはじめました。"), buttonTitle: nil, buttonAction: nil)
                    }
                }
            })
            section
            <<< ButtonRow(){
                $0.title = NSLocalizedString("SettingsViewController_UploadAllDataToiCloud_Title", comment: "現在のデータを全てiCloudにアップロードする")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                if RealmUtil.IsUseCloudRealm() == false {
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_UploadAllDataToiCloud_iCloudNotEnabled_Message", comment: "iCloudを利用していません。"), buttonTitle: nil, buttonAction: nil)
                    }
                    return
                }
                // 設定アプリ → iCloud → ストレージを管理 → ことせかい で
                // iCloud上 の ことせかい のデータをユーザが削除できるのですが、
                // これをやられると IceCream の作った Zone が消えます。
                // んで、Zone が消えるとそれらの Zone へのアクセスができなくなります。
                // これを回避するにはもう一回 Zone を作ってやらないといけないのですが、
                // Zone を作ったかどうかは IceCream 側で UserDefaults を使って保存されているため、
                // これを消し飛ばした後、SyncEngine を作り直す事で初期化処理時に Zone を再生成するcodeが走ります。
                RealmUtil.ForceClearIceCreamCustomZoneCreatedFlug()
                RealmUtil.stopSyncEngine()
                try! RealmUtil.EnableSyncEngine()
                RealmUtil.CloudPush()
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_UploadAllDataToiCloud_Message", comment: "全てのデータをiCloudにアップロードし始めました。データ量が多ければ多いほどアップロード完了まで時間がかかります。"), buttonTitle: nil, buttonAction: nil)
                }
            })
            section
            <<< SwitchRow() {
                $0.title = NSLocalizedString("SettingsViewController_isUseWebSearchTabDisabledSite_Title", comment: "Web検索タブ で実験中のサイトを表示する")
                $0.value = NovelSpeakerUtility.isUseWebSearchTabDisabledSite
                $0.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                guard let value = row.value else { return }
                NovelSpeakerUtility.isUseWebSearchTabDisabledSite = value
                NovelSearchViewController.SearchInfoCacheClear()
            })
            #if !os(watchOS)
            // 着手順4: SiteInfo の checkTargets を全件スクレイプ検査して結果を表示する(手動実行)。
            section
            <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsTableViewController_ScrapeInspectButtonTitle", comment: "今すぐ全サイトを検査する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection(
                {
                    [weak self] _,
                    _ in
                    guard let self = self else { return }
                    let inspector = ScrapeInspector()
                    _ = NiftyUtility.EasyDialogNoButton(
                        viewController: self,
                        title: nil,
                        message: NSLocalizedString("SettingsTableViewController_ScrapeInspectProgressMessage", comment: "検査中…\n(しばらくお待ちください)"),
                        completion: { dialog in
                            inspector.InspectAll(
                                progress: nil,
                                completion: { results in
                                    _ = inspector // InspectAll は内部で [weak self] のため、完了まで inspector を保持する
                                    let report = ScrapeInspector.report(results: results)
                                    DispatchQueue.main.async {
                                        dialog.dismiss(
                                            animated: false,
                                            completion: {
                                NiftyUtility.EasyDialogBuilder(self)
                                    .textView(content: report, heightMultiplier: 0.6)
                                    .addButton(title: NSLocalizedString("SettingsTableViewController_AppInformation_CopyLogButtonTitle", comment: "このログをコピーする")) { d in
                                        UIPasteboard.general.setValue(report, forPasteboardType: "public.text")
                                        DispatchQueue.main.async { d.dismiss(animated: true, completion: nil) }
                                    }
                                    .addButton(title: NSLocalizedString("OK_button", comment: "OK")) { d in
                                        DispatchQueue.main.async { d.dismiss(animated: true, completion: nil) }
                                    }.build().show()
                            })
                        }
                    })
                })
            })
            section
            <<< SwitchRow("IsSiteInfoEditorSpreadsheetCopyEnabled") { row in
                row.title = NSLocalizedString("SiteInfoEditor_DebugEnableSpreadsheetCopy", comment: "SiteInfoエディタに「スプレッドシート用にコピー」を表示する")
                row.value = NovelSpeakerUtility.GetIsSiteInfoEditorSpreadsheetCopyEnabled()
                row.cell.textLabel?.numberOfLines = 0
            }.onChange({ row in
                guard let value = row.value else { return }
                NovelSpeakerUtility.SetIsSiteInfoEditorSpreadsheetCopyEnabled(isEnabled: value)
            })
            section
            <<< SwitchRow("isDumpEditMenuEnabledSwitchRow") { row in
                row.title = "本文を長押しした時のメニューの中身を「アプリ内エラーのお知らせ」に記録する"
                row.cell.textLabel?.numberOfLines = 0
                row.value = EditMenuFilter.IsDumpEditMenuEnabled()
            }.onChange({ row in
                EditMenuFilter.SetIsDumpEditMenuEnabled(row.value ?? false)
            })
            #endif

            /*
            section
            <<< ButtonRow() {
                $0.title = "iCloud pull (with remove server change token)"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_CloudPullProcessingDialog", comment: "iCloud からデータを読み込み中です。"), completion: { (dialog) in
                        RealmUtil.stopSyncEngine()
                        RealmUtil.ForceRemoveIceCreamDatabaseSyncTokens()
                        try! RealmUtil.EnableSyncEngine()
                        RealmUtil.WaitAllLongLivedOperationIDCleared(completion: {
                            RealmUtil.CheckCloudDataIsValid { (result) in
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: nil)
                                }
                            }
                        })
                    })
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "iCloud pull (normal pull)"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_CloudPullProcessingDialog", comment: "iCloud からデータを読み込み中です。"), completion: { (dialog) in
                        DispatchQueue.main.async {
                            try! RealmUtil.EnableSyncEngine()
                            RealmUtil.CloudPull()
                            dialog.dismiss(animated: false, completion: nil)
                        }
                    })
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "iCloud push"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_CloudPushProcessingDialog", comment: "iCloud 側へデータを書き込み中です。"), completion: { (dialog) in
                        DispatchQueue.main.async {
                            try! RealmUtil.EnableSyncEngine()
                            RealmUtil.CloudPush()
                            dialog.dismiss(animated: false, completion: nil)
                        }
                    })
                }
            })
            */
            /*
            section
            <<< ButtonRow() {
                $0.title = "次回起動時に CoreData(旧データベース) の情報に書き戻す"
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                CoreDataToRealmTool.UnregisterConvertFromCoreDataFinished()
                DispatchQueue.main.async {
                    NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: "次回起動時に CoreData(旧データベース) の情報に書き戻すように設定しました。", buttonTitle: nil, buttonAction: nil)
                }
            })
            */
        
            /*
            section
            <<< LabelRow() {
                $0.title = "以下は cookie 周りの処理を行う物です。一部は Xcode でログを確認しないと意味が無いボタンになります。"
                $0.cell.textLabel?.numberOfLines = 0
            }
            section
            <<< ButtonRow() {
                $0.title = "dump(URLSession.shared)"
            }.onCellSelection({ (cellOf, row) in
                NiftyUtility.getAllCookies { (cookieArray) in
                    guard let cookieArray = cookieArray else {
                        print("NiftyUtility.getAllCookies return nil")
                        return
                    }
                    NiftyUtility.DumpHTTPCookieArray(cookieArray: cookieArray)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "dump(WkWebView)"
            }.onCellSelection({ (cellOf, row) in
                let headlessClient = HeadlessHttpClient()
                headlessClient.getAllCookies { (cookieArray) in
                    guard let cookieArray = cookieArray else {
                        print("headlessClient.getAllCookies return nil")
                        return
                    }
                    NiftyUtility.DumpHTTPCookieArray(cookieArray: cookieArray)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "dump(Realm)"
            }.onCellSelection({ (cellOf, row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let cookieArray = RealmGlobalState.GetInstanceWith(realm: realm)?.GetCookieArray() else {
                        print("dump(Realm) failed. cookieArray is nil")
                        return
                    }
                    NiftyUtility.DumpHTTPCookieArray(cookieArray: cookieArray)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "save to Realm(URLSession.shared)"
            }.onCellSelection({ (cellOf, row) in
                HTTPCookieSyncTool.shared.Save()
            })
            <<< ButtonRow() {
                $0.title = "save to Realm(WkWebView)"
            }.onCellSelection({ (cellOf, row) in
                let headlessClient = HeadlessHttpClient()
                headlessClient.getAllCookies { (cookieArray) in
                    guard let cookieArray = cookieArray else {
                        print("headlessClient.getAllCookies return nil")
                        return
                    }
                    RealmUtil.Write { (realm) in
                        HTTPCookieSyncTool.shared.SaveCookiesFromCookieArrayWith(realm: realm, cookieArray: cookieArray)
                    }
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "load to URLSession.shared"
            }.onCellSelection({ (cellOf, row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let cookieArray = RealmGlobalState.GetInstanceWith(realm: realm)?.GetCookieArray() else {
                        print("load to URLSession.shared error. can not get cookieArray.")
                        return
                    }
                    guard let cookieStorage = URLSession.shared.configuration.httpCookieStorage else {
                        print("load to URLSession.shared error. can not get cookieStorage for URLSession.shared")
                        return
                    }
                    NiftyUtility.AssignCookieArrayToCookieStorage(cookieArray: cookieArray, cookieStorage: cookieStorage)
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "load to WkWebView"
            }.onCellSelection({ (cellOf, row) in
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let cookieArray = RealmGlobalState.GetInstanceWith(realm: realm)?.GetCookieArray() else {
                        print("load to URLSession.shared error. can not get cookieArray.")
                        return
                    }
                    let client = HeadlessHttpClient()
                    client.AssignCookieArray(cookieArray: cookieArray) {
                        print("load to WkWebview done.")
                    }
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "RemoveAll(URLSession.shared)"
            }.onCellSelection({ (cellOf, row) in
                guard let cookieStorage = URLSession.shared.configuration.httpCookieStorage else {
                    print("cookieStorage is nil")
                    return
                }
                NiftyUtility.RemoveAllCookieInCookieStorage(cookieStorage: cookieStorage)
                print("RemoveAllCookieInCookieStorage executed.")
            })
            section
            <<< ButtonRow() {
                $0.title = "RemoveAll(headless)"
            }.onCellSelection({ (cellOf, row) in
                let headlessClient = HeadlessHttpClient()
                headlessClient.removeAllCookies {
                    print("headlessClient.removeAllCookies done.")
                }
            })
            section
            <<< ButtonRow() {
                $0.title = "RemoveAll(realm)"
            }.onCellSelection({ (cellOf, row) in
                RealmUtil.Write { (realm) in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else {
                        print("RemoveAll(realm) failed. globalState is nil")
                        return
                    }
                    globalState.MergeCookieArrayWith(realm: realm, cookieArray: [])
                }
            })
            */
            #if DEBUG && !targetEnvironment(macCatalyst)
            section <<< SwitchRow("IrodoriPrefetchLogProbeEnabled") {
                $0.title = "Irodori-TTS：ロック中のCPU時間を計測"
                $0.value = UserDefaults.standard.bool(forKey: IrodoriRuntime.prefetchLogProbeEnabledKey)
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.switchControl.accessibilityIdentifier = "IrodoriPrefetchLogProbeEnabled"
            }.onChange { row in
                UserDefaults.standard.set(row.value == true, forKey: IrodoriRuntime.prefetchLogProbeEnabledKey)
            }
            section <<< SwitchRow("IrodoriPrefetchDetailLogEnabled") {
                $0.title = "Irodori-TTS：先読みの詳細ログを記録"
                $0.value = IrodoriRuntime.prefetchDetailLoggingEnabled()
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.switchControl.accessibilityIdentifier = "IrodoriPrefetchDetailLogEnabled"
            }.onChange { row in
                UserDefaults.standard.set(row.value != true, forKey: IrodoriRuntime.prefetchDetailLogDisabledKey)
            }
            #endif
            section
            <<< SwitchRow("isDebugMenuAlreadyEnabledSwitchRow") {
                $0.title = NSLocalizedString("SettingsViewController_isDebugMenuAlreadyEnabled_Title", comment: "このデバッグ用メニューを常にONにする")
                $0.value = NovelSpeakerUtility.isDebugMenuAlwaysEnabled
                $0.cell.textLabel?.numberOfLines = 0
            }.onChange({ (row) in
                guard let value = row.value else { return }
                NovelSpeakerUtility.isDebugMenuAlwaysEnabled = value
            })
            form +++ section
    }

    func AssignMessageTo(tag:Int, text:String, dialog:EasyDialog) {
        DispatchQueue.main.async {
            if let label = dialog.view.viewWithTag(tag) as? UILabel {
                label.text = text
            }
        }
    }
    
    private func reflectActualCloudMode() {
        guard let row=form.rowBy(tag:"IsUseiCloud") as? SwitchRow else{return}
        row.value=RealmUtil.IsUseCloudRealm();row.updateCell()
    }

    private func showCloudEnableBlocked(_ reason:RealmUtil.CloudEnableBlock,stopProbe:Bool=false) {
        if stopProbe && !RealmUtil.IsUseCloudRealm(){RealmUtil.stopSyncEngine()}
        reflectActualCloudMode()
        let key=reason == .localReviewData
            ? "SettingsViewController_CloudEnableHeldLocalReview" : "SettingsViewController_CloudEnableHeldUnreadable"
        NiftyUtility.EasyDialogOneButton(viewController:self,title:nil,message:NSLocalizedString(key,comment:"Cloud enable stopped, local data preserved"),
                                        buttonTitle:nil,buttonAction:nil)
    }

    private func preflightCloudEnable(stopProbe:Bool=false)->Bool {
        guard let reason=RealmUtil.cloudEnableBlock() else{return true}
        showCloudEnableBlocked(reason,stopProbe:stopProbe);return false
    }

    private func finishCloudEnable(startVersionChecker:Bool,onSuccess:()->Void) {
        switch RealmUtil.ChangeToCloudRealm() {
        case .blocked(let reason):showCloudEnableBlocked(reason,stopProbe:true)
        case .committed:
            if startVersionChecker{NiftyUtility.StartiCloudDataVersionChecker()}
            onSuccess()
        }
    }

    func overrideiCloudToLocal() {
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogNoButton(
                viewController: self, title: NSLocalizedString("SettingsViewController_CopyingCloudToLocal", comment: "iCloud側のデータを端末側のデータへ変換中"), message: "-", completion: { (dialog) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        autoreleasepool {
                            guard let cloudRealm = try? RealmUtil.GetCloudRealm(), let localRealm = try? RealmUtil.GetLocalRealm() else {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: {
                                        DispatchQueue.main.async {
                                            NiftyUtility.EasyDialogOneButton(
                                                viewController: self,
                                                title: nil,
                                                message: NSLocalizedString("SettingsViewController_CopyCloudToLocalFailed", comment: "iCloudのデータの取得に失敗しました。") + "(1)",
                                                buttonTitle: nil,
                                                buttonAction: nil)
                                            self.reflectActualCloudMode()
                                        }
                                    })
                                }
                                return
                            }
                            do {
                                try RealmToRealmCopyTool.DoCopy(from: cloudRealm, to: localRealm, progress: { (text) in
                                    self.AssignMessageTo(tag: 100, text: text, dialog: dialog)
                                })
                            }catch {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: {
                                        NiftyUtility.EasyDialogOneButton(
                                            viewController: self,
                                            title: nil,
                                            message: NSLocalizedString("SettingsViewController_CopyCloudToLocalFailed", comment: "iCloudのデータの取得に失敗しました。") + "(2)",
                                            buttonTitle: nil, buttonAction: nil)
                                        self.reflectActualCloudMode()
                                    })
                                }
                                return
                            }
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: false) {
                                    RealmUtil.ChangeToLocalRealm()
                                    NiftyUtility.EasyDialogOneButton(
                                        viewController: self,
                                        title: nil,
                                        message: NSLocalizedString("SettingsViewController_iCloudDisable_done", comment: "iCloud同期を停止しました"),
                                        buttonTitle: nil,
                                        buttonAction: nil)
                                }
                            }
                        }
                    }

            })
        }
    }
    
    func removeICloudDataAndUploadLocalData() {
        // TODO RealmUtil.ClearCloudRealmModels() は iCloud 同期が終わっていない状態で呼び出すと消し損ないが発生するのであまりよろしくありません。
        DispatchQueue.main.async {
            guard self.preflightCloudEnable(stopProbe:true) else{return}
            NiftyUtility.EasyDialogNoButton(viewController: self, title: NSLocalizedString("SettingsViewController_RemoveICloudData", comment: "iCloud側に残っているデータを消去しています"), message: nil) { (dialog) in
                RealmUtil.ClearCloudRealmModels()
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false) {
                        self.overrideLocalToiCloud()
                    }
                }
            }
        }
    }
    
    func overrideLocalToiCloud() {
        DispatchQueue.main.async {
            guard self.preflightCloudEnable(stopProbe:true) else{return}
            NiftyUtility.EasyDialogNoButton(
                viewController: self, title: NSLocalizedString("SettingsViewController_CopyingLocalToCloud", comment: "現在のデータをiCloud側に登録中"), message: "-", completion: { (dialog) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        autoreleasepool {
                            if let reason=RealmUtil.cloudEnableBlock() {
                                DispatchQueue.main.async {dialog.dismiss(animated:false){self.showCloudEnableBlocked(reason,stopProbe:true)}}
                                return
                            }
                            RealmUtil.ForceRemoveIceCreamDatabaseSyncTokens()
                            RealmUtil.CloudPull()
                            guard let cloudRealm = try? RealmUtil.GetCloudRealm(), let localRealm = try? RealmUtil.GetLocalRealm() else {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: {
                                        DispatchQueue.main.async {
                                            NiftyUtility.EasyDialogOneButton(
                                                viewController: self,
                                                title: nil,
                                                message: NSLocalizedString("SettingsViewController_CopyLocalToCloudFailed", comment: "現在のデータのiCloud側への登録に失敗しました。") + "(1)",
                                                buttonTitle: nil, buttonAction: nil)
                                            guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                            row.value = false
                                            row.updateCell()
                                            RealmUtil.ChangeToLocalRealm()
                                        }
                                    })
                                }
                                return
                            }
                            do {
                                try RealmToRealmCopyTool.DoCopy(from: localRealm, to: cloudRealm, progress: { (text) in
                                    self.AssignMessageTo(tag: 100, text: text, dialog: dialog)
                                })
                            }catch {
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false, completion: {
                                        NiftyUtility.EasyDialogOneButton(
                                            viewController: self,
                                            title: nil,
                                            message: NSLocalizedString("SettingsViewController_CopyLocalToCloudFailed", comment: "現在のデータのiCloud側への登録に失敗しました。") + "(2)",
                                            buttonTitle: nil, buttonAction: nil)
                                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                        row.value = false
                                        row.updateCell()
                                        RealmUtil.ChangeToLocalRealm()
                                    })
                                }
                                return
                            }
                            DispatchQueue.main.async {
                                dialog.dismiss(animated: false) {
                                    self.finishCloudEnable(startVersionChecker:false) {
                                    NiftyUtility.EasyDialogLongMessageDialog(
                                        viewController: self,
                                        message: NSLocalizedString("SettingsViewController_iCloudEnable_done", comment: "iCloud同期を開始しました。\n同期は開始されましたが、端末側に保存されているデータをiCloud側へ登録する作業は続いています。\n端末側に保存されているデータが多い場合には、iCloud側への転送が終わるまでかなりの時間がかかる可能性があります。\nなお、残念ながらiCloud側への転送が終わったかどうかを知るすべが(開発者の知る限りでは)ありません。Appleの解説によると24時間の間はアプリを再度立ち上げれば転送を継続してくれるそうですが、機内モードにすると全てを諦められてしまうなどといった問題があるという話をWeb上でみかけたりしましたので、あまり安心はできないかもしれません。\n一応未送信や未受信のデータがある場合には通信中のインジケータを回すように努力はしますが、このインジケータが消えた事で送信が終了したというわけではないかもしれない、という事を理解しておいてください。"))
                                    }
                                }
                            }
                        }
                    }

            })
        }
    }
    
    func ChooseUseiCloudDataOrOverrideLocalData() {
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
            .label(text: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData", comment: "iCloud側に利用可能なデータが存在するようです。iCloud側のデータをそのまま利用するか、現在のデータでiCloud上のデータを上書きするかを選択してください。"))
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseiCloud", comment: "iCloudのデータをそのまま利用する"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false) {
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogTwoButton(
                                viewController: self,
                                title: nil,
                                message: NSLocalizedString("SettingsViewController_IsUseiCloud_ConifirmRemoveLocalData", comment: "iCloud上のデータを利用する事にします。現在のデータは破棄されます。この操作は元に戻せません。よろしいですか？"),
                                button1Title: nil, // cancel
                                button1Action: {
                                    DispatchQueue.main.async {
                                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                        row.value = false
                                        row.updateCell()
                                        RealmUtil.ChangeToLocalRealm()
                                    }
                                },
                                button2Title: nil, // OK
                                button2Action: {
                                    DispatchQueue.main.async {
                                        self.finishCloudEnable(startVersionChecker:true) {
                                        NiftyUtility.EasyDialogLongMessageDialog(
                                            viewController: self,
                                            message: NSLocalizedString("SettingsViewController_iCloudEnable_done", comment: "iCloud同期を開始しました"))
                                        }
                                    }
                                }
                            )
                        }
                    }
                }
            })
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseLocal", comment: "現在のデータでiCloud上のデータを上書きする"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.overrideLocalToiCloud()
                    })
                }
            })
                /*
                 removeICloudDataAndUploadLocalData() は
                 RealmUtil.ClearCloudRealmModels() を内部で呼び出しますが、
                 RealmUtil.ClearCloudRealmModels() は
                 iCloud 同期が終わっていない状態で呼び出すと消し損ないが発生するため、
                 利用すべきではありません。
                 そのため、今の所は
                 iCloud上のデータを消して現在のデータを送信する機能は有効化できません。
                 やるとするなら、設定アプリ側で → iCloud → ストレージを管理 → ことせかい → データを削除 みたいな感じで消すのが良さそうです。
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseLocalOnly", comment: "iCloud上のデータは全て消去し、現在のデータをiCloudに送信する"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.removeICloudDataAndUploadLocalData()
                    })
                }
            })
                 */
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_Cancel", comment: "iCloud同期をやめる(キャンセル)"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: nil)
                    guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                    row.value = false
                    row.updateCell()
                    RealmUtil.ChangeToLocalRealm()
                }
            })
            .build().show()
        }
    }
    
    // データは入っているけれど完全ではないぽい iCloudデータ を受信してしまったけれどどうする？
    // とユーザに尋ねる
    func ChooseInvalidiCloudDataProcess() {
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
            .textView(content: NSLocalizedString("SettingsViewController_ChooseInvalidiCloudData_Message", comment: "iCloud 側にデータが存在する事は確認したのですが、ことせかい で利用するために必須のデータを取得できませんでした。\n\nネットワークの状態が悪い場合や iCloud側 に保存されているデータの量が多かった場合、以前 iCloud同期 を行った端末のデータが iCloud側 へ転送しきれていなかった場合といったような色々な場合が考えられますが、とにかくこのままでは正常に利用する事はできそうにありません。\n\nなお、この端末にあるデータを iCloud側 に上書き保存する形で iCloud同期 を ON にする事もできます。iCloud側 に上書き保存する場合、iCloud側とこの端末側の両方に存在する設定や小説はこの端末側の値に、iCloud側にしか存在しない設定や小説はiCloud側の物が残るという形になります。\n\n上書き保存する形でiCloud同期を開始しますか？"), heightMultiplier: 0.65)
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseLocal", comment: "現在のデータでiCloud上のデータを上書きする"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.overrideLocalToiCloud()
                    })
                }
            })
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_Cancel", comment: "iCloud同期をやめる(キャンセル)"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: nil)
                    guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                    row.value = false
                    row.updateCell()
                    RealmUtil.ChangeToLocalRealm()
                }
            })
            .build().show()
        }
    }
    // 同期の途中で強制的に停止させられたのでこの後どうするかを全てユーザに委ねる
    func ChooseiCloudDataProcessForInterruptedSync() {
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
            .textView(content: NSLocalizedString("SettingsViewController_ChooseiCloudDataProcessForInterruptedSync_Message", comment: "iCloud 側のデータ取得中に中断されました。\nネットワークの状態が悪い場合やiCloud側に保存されているデータの量が多かった場合にはiCloud上のデータの読み込みにかなりの時間がかかる場合があり、そのような場合などで中断される場合がこの動作に当たります。ただし、iCloud側に正しいデータが保存されていることが確認できていません。このままiCloud側のデータを信用して「iCloud側のデータをそのまま利用する」こともできますが、動作がおかしくなる可能性があります(単にデータの受信ができていないだけで、問題なく動作する可能性もなきにしもあらずです)。また、「現在のデータでiCloud上のデータを上書きする」事で現在iCloud側に保存されているデータは破壊されますが、このままのデータで使い続けることもできます。"), heightMultiplier: 0.45)
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseiCloud", comment: "iCloudのデータをそのまま利用する"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false) {
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogTwoButton(
                                viewController: self,
                                title: nil,
                                message: NSLocalizedString("SettingsViewController_IsUseiCloud_ConifirmRemoveLocalData", comment: "iCloud上のデータを利用する事にします。現在のデータは破棄されます。この操作は元に戻せません。よろしいですか？"),
                                button1Title: nil, // cancel
                                button1Action: {
                                    DispatchQueue.main.async {
                                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                        row.value = false
                                        row.updateCell()
                                        RealmUtil.ChangeToLocalRealm()
                                    }
                                },
                                button2Title: nil, // OK
                                button2Action: {
                                    DispatchQueue.main.async {
                                        self.finishCloudEnable(startVersionChecker:true) {
                                        NiftyUtility.EasyDialogLongMessageDialog(
                                            viewController: self,
                                            message: NSLocalizedString("SettingsViewController_iCloudEnable_done", comment: "iCloud同期を開始しました"))
                                        }
                                    }
                                }
                            )
                        }
                    }
                }
            })
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_ChooseLocal", comment: "現在のデータでiCloud上のデータを上書きする"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.overrideLocalToiCloud()
                    })
                }
            })
            .addButton(title: NSLocalizedString("SettingsViewController_IsUseiCloud_ChooseiCloudDataOrLocalData_Cancel", comment: "iCloud同期をやめる(キャンセル)"), callback: { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: nil)
                    guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                    row.value = false
                    row.updateCell()
                    RealmUtil.ChangeToLocalRealm()
                }
            })
            .build().show()
        }
    }

    func CheckiCloudDataForiCloudEnable() {
        DispatchQueue.main.async {
            guard self.preflightCloudEnable(stopProbe:false) else{return}
            // 全てのダウンロードを止めてから作業を行います。
            NovelDownloadQueue.shared.ClearAllDownloadQueue()
            NiftyUtility.EasyDialogOneButton(viewController: self,
                title: NSLocalizedString("SettingsViewController_IsUseiCloud_CheckiCloudData_pulling_Title", comment: "iCloud側のデータを確認しています"),
                message: NSLocalizedString("SettingsViewController_IsUseiCloud_CheckiCloudData_pulling", comment: "iCloud側のデータを確認しています"),
                buttonTitle: NSLocalizedString("SettingsViewController_IsUseiCloud_CheckiCloudData_pulling_cancelButton", comment: "データ確認を止める"),
                buttonAction: {
                    DispatchQueue.main.async {
                        self.ChooseiCloudDataProcessForInterruptedSync()
                    }
                }, completion: { dialog in
                    if let reason=RealmUtil.cloudEnableBlock() {
                        dialog.dismiss(animated:false){self.showCloudEnableBlocked(reason)}
                        return
                    }
                    // SyncEngine 周りを綺麗さっぱり消しておきます
                    RealmUtil.stopSyncEngine()
                    RealmUtil.ForceRemoveIceCreamDatabaseSyncTokens()
                    RealmUtil.RemoveCloudRealmFile()
                    do {
                        try RealmUtil.EnableSyncEngine()
                    }catch{
                        DispatchQueue.main.async {
                            dialog.dismiss(animated: false, completion: {
                                NiftyUtility.EasyDialogOneButton(
                                    viewController: self,
                                    title: nil,
                                    message: NSLocalizedString("SettingsViewController_IsUseiCloud_FailedSyncEngineStart", comment: "iCloud への接続に失敗しました。"),
                                    buttonTitle: nil,
                                    buttonAction: nil)
                                guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                row.value = false
                                row.updateCell()
                                RealmUtil.ChangeToLocalRealm()
                            })
                        }
                        return
                    }
                    DispatchQueue.main.async {
                        RealmUtil.CheckCloudDataIsValid(timeoutLimit: 60.0*60*24*7) { (result) in
                            func checkCloudVersionIsInvalid() -> Bool {
                                guard self.preflightCloudEnable(stopProbe:true) else{return true}
                                // iCloud側のデータバージョンが実行中のバイナリよりも新しかった場合は拒否します
                                if RealmCloudVersionChecker.CheckCloudDataHasInvalidVersion() == true {
                                    guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return false }
                                    row.value = false
                                    row.updateCell()
                                    RealmUtil.ChangeToLocalRealm()
                                    NiftyUtility
                                        .EasyDialogOneButton(viewController: self, title: NSLocalizedString("SettingsViewController_FailediCloudEnableBecauseDataVersionInvalid_Title", comment: "アプリのバージョンアップが必要です"), message: NSLocalizedString("SettingsViewController_FailediCloudEnableBecauseDataVersionInvalid_Message", comment: "iCloud側に保存されているデータは新しいバージョンで作成された物でした。iCloud同期を行うにはアプリのバージョンアップを行う必要があります。"), buttonTitle: nil, buttonAction: nil)
                                    return true
                                }
                                return false
                            }
                            switch result {
                            case .validDataAlive:
                                // iCloud側に使えそうなデータがあった
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false) {
                                        if checkCloudVersionIsInvalid() {
                                            return
                                        }
                                        self.ChooseUseiCloudDataOrOverrideLocalData()
                                    }
                                }
                                break
                            case .dataAliveButNotValid:
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false) {
                                        if checkCloudVersionIsInvalid() {
                                            return
                                        }
                                        self.ChooseInvalidiCloudDataProcess()
                                    }
                                }
                            case .networkError:
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false) {
                                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                        row.value = false
                                        row.updateCell()
                                        RealmUtil.ChangeToLocalRealm()
                                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_FailedCheck_NetworkError", comment: "iCloud側のデータ確認に失敗しました。ネットワークに接続されていないようです。機内モードになっていたり電波の届かない場所に居るなどの問題があるかもしれません。iCloud同期の初回チェックは安定したインターネット接続ができる環境で行ってください。"), buttonTitle: nil, buttonAction: nil)
                                    }
                                }
                            case .validDataNotAlive:
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false) {
                                        self.overrideLocalToiCloud()
                                    }
                                }
                            case .checkFailed:
                                DispatchQueue.main.async {
                                    dialog.dismiss(animated: false) {
                                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                                        row.value = false
                                        row.updateCell()
                                        RealmUtil.ChangeToLocalRealm()
                                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("SettingsViewController_FailedCheckIcloudDataIsValid", comment: "iCloud側のデータ確認に失敗しました。"), buttonTitle: nil, buttonAction: nil)
                                    }
                                }
                            }
                        }
                    }
            })
        }
    }
    
    func ConifirmiCloudEnable() {
        guard preflightCloudEnable() else{return}
        if RealmUtil.CheckIsCloudRealmCreated() {
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("SettingsViewController_IsNeedRestartApp_Title", comment: "アプリの再起動が必要です"), message: NSLocalizedString("SettingsViewController_IsNeedRestartApp_Message", comment: "この操作を行うためには一旦アプリを再起動させる必要があります。Appスイッチャーなどからアプリを終了させ、再度起動させた後にもう一度お試しください。"), buttonTitle: nil, buttonAction: {
                    DispatchQueue.main.async {
                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                        row.value = false
                        row.updateCell()
                    }
                })
            }
            return
        }
        
        CheckiCloudAccountStatusIsValid(okHandler: {
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogLongMessageTwoButton(
                    viewController: self,
                    title: NSLocalizedString("SettingsViewController_IsUseiCloud_ConifirmTitle", comment: "iCloud 同期を有効にしますか？"),
                    message: NSLocalizedString("SettingsViewController_IsUseiCloud_ConifirmMessage", comment: "iCloud 同期を有効にすると、ことせかい 内のデータを書き換えるたびに iCloud による通信が試みるようになります。例えば小説を開いたり、読み上げを行ったりしただけでもデータが書き換わりますので、頻繁に通信が発生する事になります。"),
                    button1Title: nil,
                    button1Action: {
                        DispatchQueue.main.async {
                            guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                            row.value = false
                            row.updateCell()
                        }
                    },
                    button2Title: nil,
                    button2Action: {
                        self.CheckiCloudDataForiCloudEnable()
                    })
            }
        }, ngHandler: { (errorDescription) in
            DispatchQueue.main.async {
                guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                
                row.value = false
                row.updateCell()
                NiftyUtility.EasyDialogOneButton(
                    viewController: self,
                    title: NSLocalizedString("SettingsViewController_InvalidiCloudStatus", comment: "iCloud の状態に問題がありました。"),
                    message: errorDescription,
                    buttonTitle: nil,
                    buttonAction: nil)
            }
        })
    }
    
    func CheckiCloudAccountStatusIsValid(okHandler:(() -> Void)?, ngHandler:((String)->Void)?) {
        RealmUtil.GetCloudAccountStatus { (accountStatus, error) in
            if let error = error {
                ngHandler?(error.localizedDescription)
                return
            }
            switch accountStatus {
            case .available:
                okHandler?()
            case .restricted:
                ngHandler?(NSLocalizedString("SettingsViewController_iCloudAccountInvalid_restricted", comment: "iCloud アカウントが制限付きの状態でしたので利用できません。"))
            case .noAccount:
                ngHandler?(NSLocalizedString("SettingsViewController_iCloudAccountInvalid_noAccount", comment: "iCloud アカウントが設定されていません。"))
            case .temporarilyUnavailable:
                ngHandler?(NSLocalizedString("SettingsViewController_iCloudAccountInvalid_temporarilyUnavailable", comment: "iCloud アカウントが利用できない状態のようです。(temporarilyUnavailable)"))
            case .couldNotDetermine:
                fallthrough
            @unknown default:
                ngHandler?(NSLocalizedString("SettingsViewController_iCloudAccountInvalid_cloudNotDetermine", comment: "iCloud アカウントの状態を取得できませんでした。"))
            }
        }
    }
    
    private func confirmRecoverCloudOperations() {
        guard !isRemovingCloudData else { return }
        guard !RealmUtil.IsUseCloudRealm() else {
            NiftyUtility.EasyDialogMessageDialog(viewController: self,
                message: NSLocalizedString("CloudRecovery_DisableSync", comment: "先に同期をOFFにしてください"))
            return
        }
        let alert = UIAlertController(
            title: NSLocalizedString("CloudRecovery_Title", comment: "iCloudの処理を確認・再開する"),
            message: NSLocalizedString("CloudRecovery_Confirm", comment: "処理を再開することの説明"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel_button", comment: "キャンセル"), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("CloudRecovery_Run", comment: "確認・再開"), style: .default) { [weak self, weak alert] _ in
            alert?.dismiss(animated: true) { self?.removeCloudSyncData(removeData: false) }
        })
        present(alert, animated: true)
    }

    private func confirmRemoveCloudSyncData() {
        guard !isRemovingCloudData else { return }
        guard !RealmUtil.IsUseCloudRealm() else {
            NiftyUtility.EasyDialogMessageDialog(viewController: self,
                message: NSLocalizedString("CloudDataRemoval_DisableSync", comment: "先に同期をOFFにしてください"))
            return
        }
        let alert = UIAlertController(
            title: NSLocalizedString("CloudDataRemoval_Title", comment: "iCloud上のことせかいのデータを削除"),
            message: NSLocalizedString("CloudDataRemoval_Confirm", comment: "iCloudデータ削除の警告"),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel_button", comment: "キャンセル"), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("CloudDataRemoval_Delete", comment: "削除"), style: .destructive) { [weak self, weak alert] _ in
            alert?.dismiss(animated: true) { self?.removeCloudSyncData() }
        })
        present(alert, animated: true)
    }

    private func removeCloudSyncData(removeData: Bool = true) {
        guard !isRemovingCloudData else { return }
        isRemovingCloudData = true
        let syncRow = form.rowBy(tag: "IsUseiCloud") as? SwitchRow
        syncRow?.disabled = true
        syncRow?.updateCell()
        let progress = UIAlertController(
            title: NSLocalizedString(removeData ? "CloudDataRemoval_Progress" : "CloudRecovery_Progress", comment: "iCloud処理の進行状況"),
            message: NSLocalizedString("CloudDataRemoval_KeepOpen", comment: "アプリを開いたままお待ちください"),
            preferredStyle: .alert)
        progress.isModalInPresentation = true
        present(progress, animated: true) {
            let completion: (Result<Void, Error>) -> Void = { [weak self] result in
                guard let self = self else { return }
                self.isRemovingCloudData = false
                syncRow?.disabled = false
                syncRow?.updateCell()
                let message: String
                switch result {
                case .success:
                    message = NSLocalizedString(removeData ? "CloudDataRemoval_Done" : "CloudRecovery_Done", comment: "処理が完了しました")
                case .failure(let error):
                    message = NSLocalizedString(removeData ? "CloudDataRemoval_Failed" : "CloudRecovery_Failed", comment: "処理を完了できませんでした")
                        + "\n\n" + error.localizedDescription
                }
                progress.dismiss(animated: true) {
                    NiftyUtility.EasyDialogMessageDialog(viewController: self, message: message)
                }
            }
            if removeData { RealmUtil.RemoveAllCloudSyncData(completion: completion) }
            else { RealmUtil.RecoverOutstandingCloudOperations(completion: completion) }
        }
    }

    func ConifirmiCloudDisable() {
        if RealmUtil.CheckIsLocalRealmCreated() {
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("SettingsViewController_IsNeedRestartApp_Title", comment: "アプリの再起動が必要です"), message: NSLocalizedString("SettingsViewController_IsNeedRestartApp_Message", comment: "この操作を行うためには一旦アプリを再起動させる必要があります。Appスイッチャーなどからアプリを終了させ、再度起動させた後にもう一度お試しください。"), buttonTitle: nil, buttonAction: {
                    DispatchQueue.main.async {
                        guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                        row.value = true
                        row.updateCell()
                    }
                })
            }
            return
        }
        CheckiCloudAccountStatusIsValid(okHandler: {
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogTwoButton(
                    viewController: self,
                    title: NSLocalizedString("SettingsViewController_IsUseiCloud_ConifirmTitle_disable", comment: "iCloud 同期を無効にしますか？"),
                    message: nil,
                    button1Title: nil,
                    button1Action: {
                        DispatchQueue.main.async {
                            guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                            row.value = true
                            row.updateCell()
                        }
                    },
                    button2Title: nil,
                    button2Action: {
                        self.overrideiCloudToLocal()
                })
            }
        }) { (errorDescription) in
            DispatchQueue.main.async {
                guard let row = self.form.rowBy(tag: "IsUseiCloud") as? SwitchRow else { return }
                row.value = true
                row.updateCell()
                NiftyUtility.EasyDialogOneButton(
                    viewController: self,
                    title: NSLocalizedString("SettingsViewController_InvalidiCloudStatus", comment: "iCloud の状態に問題がありました。"),
                    message: errorDescription,
                    buttonTitle: nil,
                    buttonAction: nil)
            }
        }
    }
    
    // 新規のユーザ本を追加して、編集ページに遷移する
    func CreateNewUserText(){
        performSegue(withIdentifier: "CreateNewUserTextSegue", sender: self)
        /* MEMO: 自前でWidgetを配置することができればこういう感じで segue を使わずに画面遷移しようと思っています。
        let novel = RealmNovel()
        let nextViewController = EditBookViewController()
        nextViewController.targetNovel = novel
        self.navigationController?.pushViewController(nextViewController, animated: true)
         */
    }
    /// 標準で用意された読み上げ辞書を上書き追加します。
    func AddDefaultSpeechModSetting(){
        RealmUtil.RealmBlock { (realm) -> Void in
            NovelSpeakerUtility.OverrideDefaultSpeechModSettingsWith(realm: realm)
        }
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
                .label(text: NSLocalizedString("SettingTableViewController_AnAddressAddedAStandardParaphrasingDictionary", comment: "標準の読み替え辞書を上書き追加しました。"))
                .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: {dialog in
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false)
                    }
                })
                .build().show()
        }
    }
    /// 標準で用意された読み上げ辞書で上書きして良いか確認した上で、上書き追加します。
    func ConfirmAddDefaultSpeechModSetting(){
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
                .title(title: NSLocalizedString("SettingTableViewController_ConfirmAddDefaultSpeechModSetting", comment:"確認"))
                .label(text: NSLocalizedString("SettingtableViewController_ConfirmAddDefaultSpeechModSettingMessage", comment:"用意された読み替え辞書を追加・上書きします。よろしいですか？"))
                .addButton(title: NSLocalizedString("Cancel_button", comment:"Cancel"), callback: { dialog in
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: true)
                    }
                })
                .addButton(title: NSLocalizedString("OK_button", comment:"OK"), callback: {dialog in
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false, completion: nil)
                    }
                    self.AddDefaultSpeechModSetting()
                })
                .build().show()
        }
    }

    @discardableResult
    func sendMailWithBinary(data:Data, fileName:String, mimeType:String) -> Bool {
        if !MFMailComposeViewController.canSendMail() {
            return false;
        }
        let picker = MFMailComposeViewController()
        picker.mailComposeDelegate = self;
        picker.setSubject(NSLocalizedString("SettingTableView_SendEmailForBackupTitle", comment:"ことせかい バックアップ"))
        var messageBody = NSLocalizedString("SettingTableView_SendEmailForBackupBody", comment:"添付されたファイルを ことせかい で読み込む事で、小説のリストが再生成されます。")
        if data.count >= 1024*1024*5 { // 5MBytes以上
            messageBody += "\r\n" + String(format: NSLocalizedString("SettingTableView_SendEmailWithLargeFileWarning", comment: "なお、今回添付されているファイルは %@ ととても大きいため、メールの転送経路によってはエラーを引き起こす可能性があります。\r\niCloud DriveのMail Dropという機能を使うとかなり大きなファイル(最大5GBytesまで)のファイルを送信できるようになるので、そちらの利用を検討したほうが良いかもしれません。"), NiftyUtility.ByteSizeToVisibleString(byteSize: data.count)) 
        }
        picker.setMessageBody(messageBody, isHTML: false)
        picker.addAttachmentData(data, mimeType: mimeType, fileName: fileName)
        present(picker, animated: true, completion: nil)
        return true;
    }
    
    /// 現在の本棚にある小説のリストを再ダウンロードするためのURLを取得して、シェアします。
    func ShareNcodeListURLScheme(){
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogBuilder(self)
            .text(content: NSLocalizedString("SettingsViewController_IsCreateFullBackup?", comment: "小説の本文まで含めた完全なバックアップファイルを生成しますか？\r\n登録小説数が多い場合は生成に膨大な時間と本体容量が必要となります。"))
            .addButton(title: NSLocalizedString("SettingsViewController_ChooseFullBackup", comment: "完全バックアップを生成する(時間がかかります)")) { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.ShareBackupData(withAllStoryContent: true)
                    })
                }
            }.addButton(title: NSLocalizedString("SettingsViewController_ChooseSmallBackup", comment: "軽量バックアップを生成する(時間はかかりません)")) { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: {
                        self.ShareBackupData(withAllStoryContent: false)
                    })
                }
            }.addButton(title: NSLocalizedString("SettingsViewController_ChooseCancel", comment: "キャンセル")) { (dialog) in
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: nil)
                }
            }.build().show()
        }
    }
    
    func ShareToFile(dataFileURL:URL, fileName:String) {
        DispatchQueue.main.async {
            let activityViewController = UIActivityViewController(activityItems: [dataFileURL], applicationActivities: nil)
            let frame = UIScreen.main.bounds
            activityViewController.popoverPresentationController?.sourceView = self.view
            activityViewController.popoverPresentationController?.sourceRect = CGRect(x: frame.width / 2 - 60, y: frame.size.height - 50, width: 120, height: 50)
            self.present(activityViewController, animated: true, completion: nil)
        }
    }
    
    func ShareBackupData(dataFileURL:URL, fileName:String) {
        if !MFMailComposeViewController.canSendMail() {
            ShareToFile(dataFileURL: dataFileURL, fileName: fileName)
            return
        }
        DispatchQueue.main.async {
            let dialog = NiftyUtility.EasyDialogBuilder(self)
            dialog.title(title: NSLocalizedString("SettingsViewController_ShareBackupDataSelectHow_Title", comment: "バックアップデータの送信方式を選んで下さい"))
                .addButton(title: NSLocalizedString("Cancel_button", comment: "Cancel"), callback: { (dialog) in
                    dialog.dismiss(animated: false, completion: nil)
                })
            .addButton(title: NSLocalizedString("SettingsViewController_ShareBackupDataSelectHow_Mail", comment: "メールに添付する"), callback: { (dialog) in
                dialog.dismiss(animated: false) {
                    if let data = try? Data(contentsOf: dataFileURL, options: .dataReadingMapped) {
                        self.sendMailWithBinary(data: data, fileName: fileName, mimeType: "application/octet-stream")
                    }else{
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("SettingsViewController_ShareBackupSelect_FailedAppendToMail", comment: "メールへのファイルの添付に失敗しました。"), message: nil, buttonTitle: nil, buttonAction: nil)
                    }
                }
            }).addButton(title: NSLocalizedString("SettingsViewController_ShareBackupDataSelectHow_ShareButton", comment: "シェア")) { (dialog) in
                dialog.dismiss(animated: false) {
                    self.ShareToFile(dataFileURL: dataFileURL, fileName: fileName)
                }
            }.build().show()
        }
    }
    /// 現在の状態をファイルにして mail に添付します。
    func ShareBackupData(withAllStoryContent:Bool){
        let labelTag = 100
        let dialog = NiftyUtility.EasyDialogBuilder(self)
            .label(text: NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……"), textAlignment: NSTextAlignment.center, tag: labelTag)
            .build()
        DispatchQueue.main.async {
            dialog.show()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let backupData = NovelSpeakerUtility.CreateBackupData(withAllStoryContent: withAllStoryContent, progress: { (description) in
                DispatchQueue.main.async {
                    if let label = dialog.view.viewWithTag(labelTag) as? UILabel {
                        label.text = NSLocalizedString("SettingsViewController_CreatingBackupData", comment: "バックアップデータ作成中です。\r\nしばらくお待ち下さい……") + "\r\n"
                            + description
                    }
                }
            }) else {
                DispatchQueue.main.async {
                    dialog.dismiss(animated: false, completion: nil)
                    NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("SettingsViewController_GenerateBackupDataFailed", comment: "バックアップデータの生成に失敗しました。"), message: nil, buttonTitle: nil, buttonAction: nil)
                }
                return
            }
            let fileName = backupData.lastPathComponent
            DispatchQueue.main.async {
                dialog.dismiss(animated: false) {
                    self.ShareBackupData(dataFileURL: backupData, fileName: fileName)
                }
            }
        }
    }
    
    // MFMailComposeViewController でmailアプリ終了時に呼び出されるのでこのタイミングで viewController を取り戻します
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        controller.dismiss(animated: true, completion: nil)
    }
    
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        if let identifier = segue.identifier {
            switch identifier {
            case "CreateNewUserTextSegue":
                if let nextViewController:EditBookViewController = segue.destination as? EditBookViewController {
                    let novelID = RealmNovel.AddNewNovelOnlyText(content: "", title: NSLocalizedString("GlobalDataSingleton_NewUserBookTitle", comment: "新規ユーザ小説"))
                    nextViewController.targetNovelID = novelID
                }
                break
            default:
                break
            }
        }
    }
    
    func documentBrowser(_ controller: UIDocumentBrowserViewController, didPickDocumentsAt documentURLs: [URL]) {
        controller.dismiss(animated: true) {
            // 一つしか pick できないと仮定しています(delegate の allowsPickingMultipleItems を false にしているのでそうなるはずです)
            guard let url = documentURLs.first else { return }
            let scope = url.startAccessingSecurityScopedResource()
            defer {
                if scope {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            NovelSpeakerUtility.ProcessURL(url: url)
        }
    }
    
    private func presentBackupFilePicker() {
        let backupTypes: [UTType] = [
            NovelSpeakerUtility.backupArchiveContentType,
            NovelSpeakerUtility.legacyBackupArchiveContentType,
            UTType(exportedAs: "com.limuraproducts.novelspeaker.backupdatauti", conformingTo: .text),
        ]
        // Import a local copy so the asynchronous restore doesn't depend on the
        // file provider's security-scoped access after the picker closes.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: backupTypes, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true) {
            // 一つしか pick できないと仮定しています(delegate の allowsPickingMultipleItems を false にしているのでそうなるはずです)
            guard let url = urls.first else { return }
            let scope = url.startAccessingSecurityScopedResource()
            defer {
                if scope {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            NovelSpeakerUtility.ProcessURL(url: url)
        }
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        controller.dismiss(animated: false)
    }
    
    @objc func multipleSelectorDone(_ item:UIBarButtonItem) {
        _ = navigationController?.popViewController(animated: true)
    }
}


#if DEBUG && IRODORI_LOCAL_AUTHORED_PREVIEW && os(iOS)
/// Entry for the alternate local-only app. The normal root starts download,
/// CloudKit, privacy-refresh, Watch and widget services even on blank data.
final class DeveloperAuthoredLocalRoot: UITableViewController {
    private var books: [(id: String, title: String)] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("AuthoredPreview_Entry", value: "Local dialogue preview (developer)", comment: "")
        tableView.accessibilityIdentifier = "DeveloperAuthoredLocalRoot"
        reloadBooks()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadBooks()
    }

    private func reloadBooks() {
        guard DeveloperAuthoredProfile.localOnly, let realm = try? RealmUtil.GetLocalRealm(),
              DeveloperAuthoredProfile.permits(realm) else { return }
        books = realm.objects(RealmNovel.self).filter("isDeleted = false AND novelID BEGINSWITH %@", DeveloperAuthoredProfile.bookPrefix)
            .sorted(byKeyPath: "createdDate", ascending: true).map { ($0.novelID, $0.title) }
        tableView.reloadData()
    }

    static func confirmCreation(from host: UIViewController, completion: @escaping (Result<String, Error>) -> Void) {
        guard DeveloperAuthoredProfile.offersCreation else { completion(.failure(AIAnalysisError.stale)); return }
        let confirm = UIAlertController(title: NSLocalizedString("AuthoredPreview_Entry", value: "Local dialogue preview (developer)", comment: ""),
            message: DeveloperAuthoredProfile.preflightDescription, preferredStyle: .alert)
        confirm.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: ""), style: .cancel))
        confirm.addAction(UIAlertAction(title: NSLocalizedString("AuthoredPreview_CreateTestBook", value: "Create a new test book", comment: ""), style: .default) { _ in
            completion(Result { try DeveloperAuthoredProfile.createConfirmed(in: RealmUtil.GetLocalRealm()) })
        })
        host.present(confirm, animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? (DeveloperAuthoredProfile.offersCreation ? 1 : 0) : books.count
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        section == 0 ? DeveloperAuthoredProfile.preflightDescription : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.accessoryType = .disclosureIndicator
        if indexPath.section == 0 {
            cell.textLabel?.text = NSLocalizedString("AuthoredPreview_CreateTestBook", value: "Create a new test book", comment: "")
            cell.accessibilityIdentifier = "DeveloperAuthoredCreate"
        } else {
            cell.textLabel?.text = books[indexPath.row].title
            cell.accessibilityIdentifier = "DeveloperAuthoredBook"
        }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            Self.confirmCreation(from: self) { [weak self] result in
                switch result {
                case .success: self?.reloadBooks()
                case .failure(let error):
                    guard let self else { return }
                    NiftyUtility.EasyDialogMessageDialog(viewController: self, message: error.localizedDescription)
                }
            }
            return
        }
        guard books.indices.contains(indexPath.row) else { return }
        let selected = books[indexPath.row]
        let menu = UIAlertController(title: selected.title, message: nil, preferredStyle: .alert)
        menu.addAction(UIAlertAction(title: NSLocalizedString("AuthoredPreview_EditText", value: "Edit text", comment: ""), style: .default) { [weak self] _ in
            let storyboard = UIStoryboard(name: "Main", bundle: nil)
            guard let editor = storyboard.instantiateViewController(withIdentifier: "AuthoredPreviewOrdinaryEditBook") as? EditBookViewController else { return }
            editor.targetNovelID = selected.id
            self?.navigationController?.pushViewController(editor, animated: true)
        })
        menu.addAction(UIAlertAction(title: NSLocalizedString("AuthoredPreview_EditDialogue", value: "Characters and dialogue", comment: ""), style: .default) { [weak self] _ in
            let editor = ManualDialogueViewController(style: .insetGrouped)
            editor.novelID = selected.id; editor.chapterNumber = 1
            self?.navigationController?.pushViewController(editor, animated: true)
        })
        menu.addAction(UIAlertAction(title: NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: ""), style: .cancel))
        present(menu, animated: true)
    }
}
#endif
