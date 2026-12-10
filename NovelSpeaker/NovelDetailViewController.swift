//
//  NovelDetailViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/06/02.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
import Eureka
import RealmSwift
import SwiftUI

class NovelDetailViewController: FormViewController, RealmObserverResetDelegate {
    private let manualDialogueNavigationState = ManualDialogueEditorNavigationState()
    public var novelID = ""
    var speakerSettingObserverToken:NotificationToken? = nil
    var speechSectionConfigObserverToken:NotificationToken? = nil
    var novelObserverToken:NotificationToken? = nil
    var tagObserverToken:NotificationToken? = nil

    // MARK: - VOICEVOX 音声の事前生成

    static let voicevoxCacheRowTag = "VoicevoxCacheGenerationRow"
    static let voicevoxCacheDeleteRowTag = "VoicevoxCacheDeleteRow"

    /// ボタンの文言。生成中は進捗を、止まっている時は貯まっている量を出す。
    /// 「ここまで作れているなら、このまま持ち出していいか」を判断できる事を狙っている。
    static func voicevoxCacheRowTitle(novelID: String) -> String {
        if VoicevoxCacheGenerator.shared.runningNovelID == novelID {
            let generating = NSLocalizedString(
                "NovelDetailViewController_VoicevoxCacheGeneratingRowTitle",
                comment: "事前生成音声を作成中(タップで確認/停止)")
            if let progress = VoicevoxCacheGenerator.shared.progress {
                return String(format: NSLocalizedString(
                    "NovelDetailViewController_VoicevoxCacheGeneratingRowTitleFormat",
                    comment: "%1$@\n%2$@"), generating, progress.description)
            }
            return generating
        }
        let summary = VoicevoxDiskCacheStore.shared.summary(novelID: novelID)
        if summary.entryCount > 0 {
            let chapterCount = VoicevoxDiskCacheStore.shared.chapterNumbers(novelID: novelID).count
            let megabytes = Double(summary.byteCount) / 1024 / 1024
            // 「続きから」とは言わない。生成は常に今の読み上げ位置から始めて
            // 作成済みを飛ばしていくので、どこから作られるかは読み上げ位置で決まる。
            return String(format: NSLocalizedString(
                "NovelDetailViewController_VoicevoxCacheGenerateRowTitleFormat",
                comment: "%1$@\n%2$@(%3$@)"),
                NSLocalizedString("NovelDetailViewController_VoicevoxCacheGenerateRowTitle",
                                  comment: "事前生成音声を今の読み上げ位置から作る"),
                VoicevoxCacheGenerationProgress.storedText(chapterCount: chapterCount, audioSeconds: summary.audioSeconds),
                String(format: "%.0fMB", megabytes))
        }
        return NSLocalizedString("NovelDetailViewController_VoicevoxCacheGenerateRowTitle",
                                 comment: "事前生成音声を今の読み上げ位置から作る")
    }

    private func toggleVoicevoxCacheGeneration() {
        VoicevoxCacheGenerationDialog.present(on: self, novelID: novelID)
    }

    @objc private func storefrontDidChange() { form.rowBy(tag: Self.voicevoxCacheRowTag)?.evaluateHidden() }

    @objc private func voicevoxCacheProgressDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let row = self.form.rowBy(tag: Self.voicevoxCacheRowTag) as? ButtonRow else { return }
            row.title = Self.voicevoxCacheRowTitle(novelID: self.novelID)
            row.updateCell()
            // 行の高さは文字数が変わっても自動では再計算されない。
            // これをしないと、複数行になった時に1行に潰れて末尾が「…」で切れる
            //(一度別の画面へ行って戻ると直る、という分かりにくい挙動になる)。
            self.tableView.beginUpdates()
            self.tableView.endUpdates()
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        self.title = NSLocalizedString("NovelDetailViewController_PageTitle", comment: "小説の詳細")
        NotificationCenter.default.addObserver(self, selector: #selector(storefrontDidChange), name: StorefrontFeaturePolicy.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(voicevoxCacheProgressDidChange), name: VoicevoxCacheGenerator.progressDidChangeNotification, object: nil)
        createCells()
        observeNovel()
        observeSpeakerSetting()
        observeSpeechSectionConfig()
        observeTag()
        registNotificationCenter()
        RealmObserverHandler.shared.AddDelegate(delegate: self)
    }
    
    deinit {
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
        self.unregistNotificationCenter()
    }
    
    func StopObservers() {
        speakerSettingObserverToken = nil
        speechSectionConfigObserverToken = nil
        novelObserverToken = nil
        tagObserverToken = nil
    }
    func RestartObservers() {
        StopObservers()
        observeNovel()
        observeSpeakerSetting()
        observeSpeechSectionConfig()
        observeTag()
    }
    
    func registNotificationCenter() {
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.RealmSettingChanged, queue: .main) { (notification) in
            DispatchQueue.main.async {
                self.navigationController?.popViewController(animated: true)
            }
        }
    }
    func unregistNotificationCenter() {
        NovelSpeakerNotificationTool.removeObserver(selfObject: ObjectIdentifier(self))
    }

    func observeNovel() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID) else { return }
            self.novelObserverToken = novel.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .error(_):
                    break
                case .change(_, let properties):
                    if properties.contains(where: { ["writer", "title"].contains($0.name) }) {
                        DispatchQueue.main.async {
                            self.form.removeAll()
                            self.createCells()
                        }
                    } else if properties.contains(where: { $0.name == "defaultSpeakerID" }) {
                        // Realm does not supply oldValue for same-thread writes.
                        DispatchQueue.main.async { [weak self] in self?.refreshDefaultSpeakerRow() }
                    }
                case .deleted:
                    DispatchQueue.main.async {
                        self.navigationController?.popViewController(animated: true)
                    }
                }
            })
        }
    }

    private static func defaultSpeakerRowTitle(_ displayTitle: String) -> String {
        NSLocalizedString("NovelDetailViewController_SpeakerAlertRowTitle", comment: "") + "：" + displayTitle
    }

    private func refreshDefaultSpeakerRow() {
        let displayTitle = RealmUtil.RealmBlock { realm in
            let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
            return RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.defaultSpeakerWith(realm: realm)?.displayTitle(standardID: standardID)
        }
        guard let row = form.rowBy(tag: "SpeakerAlertRow") as? ButtonRow, let displayTitle else {
            // If availability changed, createCells adds or removes the row.
            form.removeAll()
            createCells()
            return
        }
        row.title = Self.defaultSpeakerRowTitle(displayTitle)
        row.updateCell()
    }

    func observeSpeakerSetting() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let speakerSettingList = RealmSpeakerSetting.GetAllObjectsWith(realm: realm) else { return }
            self.speakerSettingObserverToken = speakerSettingList.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .initial(_):
                    break
                case .update(_, _, _, _):
                    DispatchQueue.main.async {
                        print("observeSpeakerSetting() reload all.")
                        self.form.removeAll()
                        self.createCells()
                    }
                case .error(_):
                    break
                }
            })
        }
    }
    func observeSpeechSectionConfig() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let sectionConfigList = RealmSpeechSectionConfig.GetAllObjectsWith(realm: realm) else { return }
            self.speechSectionConfigObserverToken = sectionConfigList.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .initial(_):
                    break
                case .update(_, _, _, _):
                    DispatchQueue.main.async {
                        print("observeSpeechSectionConfig() reload all.")
                        self.form.removeAll()
                        self.createCells()
                    }
                case .error(_):
                    break
                }
            })
        }
    }
    func observeTag() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let tagList = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Keyword) else { return }
            self.tagObserverToken = tagList.observe({ [weak self] (change) in
                guard let self = self else { return }
                switch change {
                case .initial(_):
                    break
                case .update(let objs, _, _, _):
                    for obj in objs {
                        if obj.targetNovelIDArray.contains(self.novelID) {
                            DispatchQueue.main.async {
                                guard let row = self.form.rowBy(tag: "TagsLabel") as? LabelRow else { return }
                                self.assignTagList(row: row)
                            }
                            break
                        }
                    }
                case .error(_):
                    break
                }
            })
        }
    }
    
    func assignTagList(row:LabelRow) {
        var tagListText = ""
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let tags = RealmNovelTag.SearchWith(realm: realm, novelID: self.novelID, type: RealmNovelTag.TagType.Keyword) else {
                print("can not get tags")
                return
            }
            var tagNames = Set<String>()
            for tag in tags {
                tagNames.insert(tag.name)
            }
            tagListText = Array(tagNames).sorted().joined(separator: ", ")
        }
        row.value = tagListText
    }
    
    func openInWebImportTab(url:URL) {
        BookShelfTreeViewController.LoadWebPageOnWebImportTab(url: url)
    }
    
    func createCells() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.RemoveRealmLink(), let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else {
                form +++ Section()
                <<< LabelRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_NovelLoadFailed", comment: "小説情報の取得に失敗しました。")
                }
                return
            }
            let detailSection = Section(NSLocalizedString("NovelDetailViewController_DetailSectionTitle", comment: "概要"))
            detailSection <<< LabelRow("TitleLabel") {
                $0.title = NSLocalizedString("NovelDetailViewController_Title", comment: "小説名")
                $0.value = novel.title
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    var dialog = NiftyUtility.EasyDialogBuilder(self)
                    dialog = dialog.label(text: NSLocalizedString("NovelDetailViewController_ActionSection_Title_PopupMessage", comment: "小説名を変更する事もできます。"))
                    dialog = dialog.textField(tag: 100, placeholder: nil, content: novel.title, keyboardType: .default, secure: false, focusKeyboard: true, borderStyle: .none, clearButtonMode: .always)
                    dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Copy", comment: "小説名をコピーする"), callback: { dialog in
                        if let filterTextField = dialog.view.viewWithTag(100) as? UITextField, let newString = filterTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines) {
                            dialog.dismiss(animated: false) {
                                UIPasteboard.general.string = newString
                                NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Copy_Done", comment: "小説名をコピーしました"))
                            }
                        }else{
                            dialog.dismiss(animated: false)
                        }
                    })
                    dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Popup_Cancel", comment: "変更しない")) { (dialog) in
                            dialog.dismiss(animated: false, completion: nil)
                        }
                    dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Popup_Edit", comment: "この名前に変更")) { (dialog) in
                        dialog.dismiss(animated: false, completion: {
                            if let filterTextField = dialog.view.viewWithTag(100) as? UITextField, let newString = filterTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines), RealmUtil.RealmBlock(block: { (realm) -> Bool in
                                guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novel.novelID) else { return false }
                                RealmUtil.WriteWith(realm: realm) { (realm) in
                                    novel.title = NovelSpeakerUtility.NormalizeNFC(newString)
                                    realm.add(novel)
                                }
                                return true
                            }) {
                                DispatchQueue.main.async {
                                    NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Popup_Edit_Accepted", comment: "小説名を変更しました"), message: nil, buttonTitle: nil, buttonAction: nil)
                                }
                            }else{
                                DispatchQueue.main.async {
                                    NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("NovelDetailViewController_ActionSection_Title_Popup_Edit_Rejected", comment: "小説名の変更に失敗しました"), message: nil, buttonTitle: nil, buttonAction: nil)
                                }
                            }
                        })
                    }
                    dialog.build().show()
                }
            })
            if novel.type == .URL {
                detailSection <<< LabelRow("WriterLabel") {
                    $0.title = NSLocalizedString("NovelDetailViewController_Writer", comment: "著者")
                    $0.value = novel.writer
                }.onCellSelection({ (cellOf, row) in
                    DispatchQueue.main.async {
                        var dialog = NiftyUtility.EasyDialogBuilder(self)
                        dialog = dialog.label(text: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_PopupMessage", comment: "著者名を変更する事もできます。"))
                        dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Copy", comment: "著者名をコピーする"), callback: { dialog in
                            if let filterTextField = dialog.view.viewWithTag(100) as? UITextField, let newString = filterTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines) {
                                dialog.dismiss(animated: false) {
                                    UIPasteboard.general.string = newString
                                    NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Copy_Done", comment: "著者名をコピーしました"))
                                }
                            }else{
                                dialog.dismiss(animated: false)
                            }
                        })
                        let authorName = novel.writer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !authorName.isEmpty, let navigation = self.navigationController,
                           let bookshelf = navigation.viewControllers.last(where: { $0 is BookShelfTreeViewController }) as? BookShelfTreeViewController {
                            dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_SearchBookshelf", comment: "本棚で著者名を検索する")) { [weak navigation, weak bookshelf] dialog in
                                dialog.dismiss(animated: false) {
                                    guard let navigation, let bookshelf else { return }
                                    bookshelf.applyBookshelfSearch(authorName)
                                    navigation.popToViewController(bookshelf, animated: true)
                                }
                            }
                        }
                        dialog = dialog.textField(tag: 100, placeholder: nil, content: novel.writer, keyboardType: .default, secure: false, focusKeyboard: true, borderStyle: .none, clearButtonMode: .always)
                        dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Popup_Cancel", comment: "変更しない")) { (dialog) in
                                dialog.dismiss(animated: false, completion: nil)
                            }
                        dialog = dialog.addButton(title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Popup_Edit", comment: "この名前に変更")) { (dialog) in
                            dialog.dismiss(animated: false, completion: {
                                if let filterTextField = dialog.view.viewWithTag(100) as? UITextField, let newString = filterTextField.text?.trimmingCharacters(in: .whitespacesAndNewlines), RealmUtil.RealmBlock(block: { (realm) -> Bool in
                                    guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novel.novelID) else { return false }
                                    RealmUtil.WriteWith(realm: realm) { (realm) in
                                        novel.writer = NovelSpeakerUtility.NormalizeNFC(newString)
                                        realm.add(novel)
                                    }
                                    return true
                                }) {
                                    DispatchQueue.main.async {
                                        NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Popup_Edit_Accepted", comment: "著者名を変更しました"), message: nil, buttonTitle: nil, buttonAction: nil)
                                    }
                                }else{
                                    DispatchQueue.main.async {
                                        NiftyUtility.EasyDialogOneButton(viewController: self, title: NSLocalizedString("NovelDetailViewController_ActionSection_Writer_Popup_Edit_Rejected", comment: "著者名の変更に失敗しました"), message: nil, buttonTitle: nil, buttonAction: nil)
                                    }
                                }
                            })
                        }
                        dialog.build().show()
                    }
                })

                detailSection <<< LabelRow("URLLabel") {
                    $0.title = NSLocalizedString("NovelDetailViewController_URL", comment: "URL")
                    $0.value = novel.url
                    $0.cell.accessoryType = .disclosureIndicator
                }.onCellSelection({ (cellOf, row) in
                    guard let url = URL(string: novel.url) else { return }
                    self.openInWebImportTab(url: url)
                })
                
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let chapterNumber = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID)?.readingChapterNumber, let story = RealmStoryBulk.SearchStoryWith(realm: realm, novelID: self.novelID, chapterNumber: chapterNumber), let url = URL(string: story.url) else { return }
                    detailSection <<< LabelRow() {
                        $0.title = NSLocalizedString("NovelDetailViewController_CurrentPage", comment: "現在開いているページ")
                        $0.value = story.url
                        $0.cell.textLabel?.numberOfLines = 0
                        $0.cell.accessoryType = .disclosureIndicator
                    }.onCellSelection({ (cellOf, row) in
                        self.openInWebImportTab(url: url)
                    })
                }
            }
            detailSection <<< LabelRow("TagsLabel") {
                $0.title = NSLocalizedString("NovelDetailViewController_Tags", comment: "タグ")
                $0.cell.accessoryType = .disclosureIndicator
                assignTagList(row: $0)
            }.onCellSelection({ (cellOf, row) in
                let nextViewController = NovelKeywordTagSelecterViewController()
                nextViewController.novelID = self.novelID
                self.navigationController?.pushViewController(nextViewController, animated: true)
            })
            self.form +++ detailSection
            
            let actionSection = Section(NSLocalizedString("NovelDetailViewController_ActionSectionTitle", comment: "この小説に対する操作"))
            
            actionSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_SearchButton_Title", comment: "この小説内を検索(何も入れずに検索すると章のリストを表示します)")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard let chapterNumber = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID)?.readingChapterNumber else { return }
                        StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession:true)
                        NovelSpeakerUtility.SearchStoryWithSearchDialog(storyID: RealmStoryBulk.CreateUniqueBulkID(novelID: self.novelID, chapterNumber: chapterNumber), viewController: self) { (story) in
                            StorySpeaker.shared.SetStory(story: story, withUpdateReadDate: true)
                            self.navigationController?.popViewController(animated: true)
                        }
                    }
                }
            })

            if novel.type == .URL {
                actionSection <<< ButtonRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_CheckUpdate", comment: "この小説の更新確認を行う")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.cell.accessoryType = .disclosureIndicator
                }.onCellSelection({ (cellOf, row) in
                    NovelDownloadQueue.shared.addQueue(novelID: self.novelID)
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("NovelDetailViewController_ActionSection_CheckUpdateDone_Message", comment: "更新チェックを開始しました"), buttonTitle: nil, buttonAction: nil)
                    }
                })
            }else if novel.type == .UserCreated, NovelSpeakerUtility.IsRegisteredOuterNovel(novelID: novel.novelID) {
                actionSection <<< ButtonRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_CheckUpdate", comment: "この小説の更新確認を行う")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.cell.accessoryType = .disclosureIndicator
                }.onCellSelection({ (cellOf, row) in
                    NovelDownloadQueue.shared.addQueue(novelID: self.novelID)
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("NovelDetailViewController_ActionSection_CheckUpdateDone_Message", comment: "更新チェックを開始しました"), buttonTitle: nil, buttonAction: nil)
                    }
                })
            }

            actionSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_CreateBackupForThisNovelButton", comment: "この小説のバックアップを生成する")
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    NovelSpeakerUtility.CreateNovelOnlyBackup(novelIDArray: [self.novelID], viewController: self) { (fileUrl, fileName) in
                        DispatchQueue.main.async {
                            let activityViewController = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
                            let frame = UIScreen.main.bounds
                            activityViewController.popoverPresentationController?.sourceView = self.view
                            activityViewController.popoverPresentationController?.sourceRect = CGRect(x: frame.width / 2 - 60, y: frame.size.height - 50, width: 120, height: 50)
                            self.present(activityViewController, animated: true, completion: nil)
                        }
                    }
                }
            })
            
            if novel.type == .UserCreated {
                let title = novel.title
                actionSection <<< ButtonRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_CreateWholeTextButton", comment: "この小説の本文を一つのテキストファイルとして出力する")
                    $0.cell.textLabel?.numberOfLines = 0
                }.onCellSelection({ cellOf, row in
                    var wholeText = title
                    RealmUtil.RealmBlock { realm in
                        RealmStoryBulk.SearchAllStoryFor(realm: realm, novelID: self.novelID) { story in
                            wholeText += "\n\n"
                            wholeText += story.content
                        }
                    }
                    let fileName = title.replacingOccurrences(of: "/", with: "_") + ".txt"
                    guard let data = wholeText.data(using: .utf8), let outputFilePath = NovelSpeakerUtility.CreateShareFileFromData(fileName: fileName, data: data) else { return }
                    DispatchQueue.main.async {
                        let activityViewController = UIActivityViewController(activityItems: [outputFilePath], applicationActivities: nil)
                        let frame = UIScreen.main.bounds
                        activityViewController.popoverPresentationController?.sourceView = self.view
                        activityViewController.popoverPresentationController?.sourceRect = CGRect(x: frame.width / 2 - 60, y: frame.size.height - 50, width: 120, height: 50)
                        self.present(activityViewController, animated: true, completion: nil)
                    }
                })
            }
            
            if novel.type == .URL {
                actionSection <<< ButtonRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_ShareButton", comment: "この小説のURLをシェアする")
                }.onCellSelection({ (cellOf, row) in
                    NovelSpeakerUtility.ShareStory(viewController: self, novelID: self.novelID, barButton: nil)
                })
            }
            
            actionSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_EditNovelButton", comment: "この小説を編集する")
            }.onCellSelection({ (cellOf, row) in
                DispatchQueue.main.async {
                    self.performSegue(withIdentifier: "EditUserTextSegue", sender: self)
                }
            })

            // 他の小説にこのページを追加する(本文右上ボタンを非表示にしていてもここから使える)。
            // 「このページ」は現在の読書位置の章(無ければ末尾の章)を使う。
            actionSection <<< ButtonRow() {
                $0.title = NSLocalizedString("SpeechViewButtonType_AddPageToOtherNovel", comment: "他の小説にこのページを追加する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] (cellOf, row) in
                guard let self = self else { return }
                let page:(content:String, subtitle:String)? = RealmUtil.RealmBlock { (realm) -> (String, String)? in
                    guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID) else { return nil }
                    guard let story = novel.readingChapterWith(realm: realm) ?? novel.lastChapterWith(realm: realm) else { return nil }
                    return (story.content, story.subtitle)
                }
                guard let page = page else {
                    NiftyUtility.EasyDialogMessageDialog(viewController: self, message: NSLocalizedString("AddPageToOtherNovel_NoPage", comment: "追加できるページがありません。"))
                    return
                }
                MultipleNovelIDSelectorViewController.PushSingleSelector(
                    parent: self,
                    excludeNovelID: self.novelID,
                    title: NSLocalizedString("SpeechViewButtonType_AddPageToOtherNovel", comment: "他の小説にこのページを追加する"),
                    confirmMessage: { novelTitle in
                        String(format: NSLocalizedString("AddPageToOtherNovel_ConfirmMessage", comment: "「%@」にこのページを追加しますか？"), novelTitle)
                    },
                    onConfirmed: { [weak self] targetNovelID in
                        guard let self = self else { return }
                        let result = NovelSpeakerUtility.AppendPageToNovelTail(targetNovelID: targetNovelID, content: page.content, subtitle: page.subtitle)
                        let message = result ? NSLocalizedString("AddPageToOtherNovel_Success", comment: "ページを追加しました。") : NSLocalizedString("AddPageToOtherNovel_Failure", comment: "ページの追加に失敗しました。")
                        NiftyUtility.EasyDialogMessageDialog(viewController: self, message: message)
                    })
            })

            // この小説を別の小説の末尾に追加する(全ページをコピー)。
            let novelTitleForAppend = novel.title
            actionSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_ActionSection_AppendThisNovelToOther", comment: "この小説を別の小説の末尾に追加する")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] (cellOf, row) in
                guard let self = self else { return }
                MultipleNovelIDSelectorViewController.PushSingleSelector(
                    parent: self,
                    excludeNovelID: self.novelID,
                    title: NSLocalizedString("NovelDetailViewController_ActionSection_AppendThisNovelToOther", comment: "この小説を別の小説の末尾に追加する"),
                    confirmMessage: { novelTitle in
                        String(format: NSLocalizedString("AppendNovelToOther_ConfirmMessage", comment: "「%@」の末尾に「%@」の全ページを追加しますか？"), novelTitle, novelTitleForAppend)
                    },
                    onConfirmed: { [weak self] targetNovelID in
                        guard let self = self else { return }
                        let sourceNovelID = self.novelID
                        let progressDialog = NiftyUtility.EasyDialogBuilder(self)
                            .label(text: NSLocalizedString("AppendNovelToOther_Processing", comment: "追加しています……"), textAlignment: .center)
                            .build()
                        progressDialog.show()
                        DispatchQueue.global(qos: .userInitiated).async {
                            let result = NovelSpeakerUtility.AppendAllPagesToNovelTail(sourceNovelID: sourceNovelID, targetNovelID: targetNovelID)
                            DispatchQueue.main.async {
                                progressDialog.dismiss(animated: false) {
                                    let message = result ? NSLocalizedString("AppendNovelToOther_Success", comment: "全ページを追加しました。") : NSLocalizedString("AppendNovelToOther_Failure", comment: "追加に失敗しました。")
                                    NiftyUtility.EasyDialogMessageDialog(viewController: self, message: message)
                                }
                            }
                        }
                    })
            })

            // VOICEVOX の音声を先に作って端末に貯めておく。
            //
            // 背面バッテリー駆動では iOS の CPU 上限(60秒平均で1コア相当の80%)により
            // 実時間で合成し切れず(実測: iPhone 17 Pro Max で必要CPU率128%、SE2 で226%)、
            // 読み上げが途切れ途切れになる。事前に作って置いておく以外に手が無い。
            if VoicevoxCore.isAvailableOnThisOS {
                actionSection <<< ButtonRow(Self.voicevoxCacheRowTag) {
                    $0.hidden = Condition.function([], { _ in !StorefrontFeaturePolicy.allowsOptionalFeatures })
                    $0.title = Self.voicevoxCacheRowTitle(novelID: self.novelID)
                    $0.cell.textLabel?.numberOfLines = 0
                }.cellUpdate({ [weak self] cell, _ in
                    // 「押すと何が起きるのか」が題目だけでは分かりにくいので、
                    // 生成中かどうかで説明を切り替えて VoiceOver に持たせる。
                    guard let self = self else { return }
                    cell.accessibilityHint = VoicevoxCacheGenerator.shared.runningNovelID == self.novelID
                        ? NSLocalizedString("NovelDetailViewController_VoicevoxCacheGeneratingRowHint",
                                            comment: "選ぶと、生成の進み具合を確かめたり、生成を止めたりできます。")
                        : NSLocalizedString("NovelDetailViewController_VoicevoxCacheRowHint",
                                            comment: "今の読み上げ位置から先の音声を、あらかじめ作って端末に貯めます。")
                }).onCellSelection({ [weak self] _, _ in
                    guard let self = self else { return }
                    self.toggleVoicevoxCacheGeneration()
                })
                // 削除の入口が設定タブの管理画面にしか無く、見つけられないという声があったため、
                // 作ってある時はこの小説の画面からも消せるようにする。
                if VoicevoxDiskCacheStore.shared.summary(novelID: self.novelID).entryCount > 0 {
                    actionSection <<< ButtonRow(Self.voicevoxCacheDeleteRowTag) {
                        $0.title = NSLocalizedString("NovelDetailViewController_VoicevoxCacheDeleteRowTitle",
                                                     comment: "この小説の事前生成音声を削除する")
                        $0.cell.textLabel?.numberOfLines = 0
                        $0.cell.accessibilityHint = NSLocalizedString(
                            "NovelDetailViewController_VoicevoxCacheDeleteRowHint",
                            comment: "選ぶと、この小説の事前生成音声を削除する方法を選べます。")
                    }.onCellSelection({ [weak self] _, _ in
                        guard let self = self else { return }
                        VoicevoxCacheDeleteDialog.present(on: self, novelID: self.novelID) { [weak self] in
                            guard let self = self else { return }
                            self.form.removeAll()
                            self.createCells()
                        }
                    })
                }
            }

            self.form +++ actionSection

            let settingSection = Section(NSLocalizedString("NovelDetailViewController_SettingSectionTitle", comment: "この小説専用の設定"))
            // isNeedSpeechAfterDelete
            if let speaker = novel.defaultSpeakerWith(realm: realm) {
                settingSection <<< ButtonRow("SpeakerAlertRow") { row in
                    let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
                    row.title = Self.defaultSpeakerRowTitle(speaker.displayTitle(standardID: standardID))
                }.cellUpdate { cell, _ in cell.accessibilityIdentifier = "NovelDefaultSpeaker"; cell.textLabel?.numberOfLines = 0; cell.accessoryType = .disclosureIndicator }
                .onCellSelection { [weak self] _, _ in
                    guard let self else { return }
                    let picker = SpeakerSelectionViewController(style: .insetGrouped)
                    picker.selectedID = RealmUtil.RealmBlock { realm in
                        RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID)?.defaultSpeakerWith(realm: realm)?.name
                    }
                    picker.onSelect = { [weak self] id in
                        guard let self else { return }
                        RealmUtil.RealmBlock { realm in
                            guard RealmSpeakerSetting.SearchFromWith(realm: realm, name: id) != nil, let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID) else { return }
                            RealmUtil.WriteWith(realm: realm) { _ in novel.defaultSpeakerID = id }
                        }
                    }
                    self.navigationController?.pushViewController(picker, animated: true)
                }
            }
            settingSection <<< ButtonRow() {
                $0.title = NSLocalizedString("ManualDialogue_NovelDetailEntry", comment: "Opens character and dialogue assignment")
            }.onCellSelection { [weak self] _, _ in
                guard let self else { return }
                let screen = ManualDialogueViewController(style: .insetGrouped)
                screen.navigationState = self.manualDialogueNavigationState
                screen.novelID = self.novelID
                screen.chapterNumber = RealmUtil.RealmBlock { realm in
                    RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID).map { RealmStoryBulk.StoryIDToChapterNumber(storyID: $0.m_readingChapterStoryID) } ?? 1
                }
                self.navigationController?.pushViewController(screen, animated: true)
            }.cellUpdate { cell, _ in
                cell.accessibilityIdentifier = "ManualDialogueEntry"
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
            }
            settingSection <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingsViewController_SpeechModSettingsButtonTitle", comment:"話者変更設定(会話文等で声質を変えたりする設定)")
            }.onCellSelection({ (_, _) in
                let nextViewController = SpeechSectionConfigsViewController()
                nextViewController.targetNovelID = self.novelID
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            settingSection <<< ButtonRow() {
                $0.title = NSLocalizedString("SettingTableViewController_CorrectionOfTheReading", comment:"読みの修正")
                $0.presentationMode = .segueName(segueName: "speechModSettingSegue", onDismiss: nil)
            }
            if novel.type == .URL {
                // この小説のURLにマッチする SiteInfo の中に「取り込み対象を選べる(pageElementが複数)」ものがあるか。
                // 無い場合は選択しても空画面になるだけなので、ボタンを無効化(グレーアウト)する。
                let novelURLString = novel.url
                func hasSelectableImportTargets() -> Bool {
                    return StoryHtmlDecoder.shared.SearchSiteInfoArrayFrom(urlString: novelURLString).contains { $0.pageElementDict.count > 1 }
                }
                let importSettingRow = ButtonRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_NovelImportSettingButtonTitle", comment: "この小説の取り込み対象を指定する")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.disabled = Condition(booleanLiteral: !hasSelectableImportTargets())
                }.onCellSelection({ (_, _) in
                    let siteInfoArray = StoryHtmlDecoder.shared.SearchSiteInfoArrayFrom(urlString: novelURLString).filter {
                        $0.pageElementDict.count > 1
                    }
                    let uniqueSiteInfoArray = Dictionary(siteInfoArray.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.map { $0 }
                    guard !uniqueSiteInfoArray.isEmpty else { return }
                    let swiftUIView = RealmUtil.RealmBlock { realm in
                        return NovelImportSettingSwiftUIView(sites: uniqueSiteInfoArray, scopeType: .novel, novelID: self.novelID, realmConfiguration: realm.configuration).environment(\.realmConfiguration, realm.configuration)
                    }
                    let hostingController = UIHostingController(rootView: swiftUIView)
                    self.navigationController?.pushViewController(hostingController, animated: true)
                }).cellUpdate({ (cell, row) in
                    cell.textLabel?.textAlignment = .left
                    if row.isDisabled {
                        cell.accessoryType = .none
                        cell.textLabel?.textColor = .tertiaryLabel
                    } else {
                        cell.accessoryType = .disclosureIndicator
                        cell.textLabel?.textColor = nil
                    }
                    cell.editingAccessoryType = cell.accessoryType
                })
                settingSection <<< importSettingRow
                // 詳細画面を開いた時点で SiteInfo がまだ読み込まれていない場合があるので、
                // 読み込み完了後にボタンの有効/無効を取り直す。
                if StoryHtmlDecoder.shared.siteInfoArrayArray.isEmpty {
                    StoryHtmlDecoder.shared.WaitLoadSiteInfoReady { [weak importSettingRow] _ in
                        DispatchQueue.main.async {
                            guard let importSettingRow = importSettingRow else { return }
                            importSettingRow.disabled = Condition(booleanLiteral: !hasSelectableImportTargets())
                            importSettingRow.evaluateDisabled()
                            importSettingRow.updateCell()
                        }
                    }
                }
                settingSection <<< SwitchRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_NovelUpdateCheck_SwitchRowTitle", comment: "この小説の更新確認を行わない")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.value = RealmUtil.RealmBlock { (realm) -> Bool in
                        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID) else { return false }
                        return novel.isNotNeedUpdateCheck
                    }
                }.onChange({ (row) in
                    guard let value = row.value else { return }
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: self.novelID), novel.isNotNeedUpdateCheck != value else { return }
                        RealmUtil.WriteWith(realm: realm) { (realm) in
                            novel.isNotNeedUpdateCheck = value
                            realm.add(novel, update: .modified)
                        }
                    }
                })
            }
            if novel.type == .UserCreated, let outerNovelAttribute = NovelSpeakerUtility.GetOuterNovelAttributes(novelID: novel.novelID) {
                let novelID = novel.novelID
                settingSection <<< SwitchRow() {
                    $0.title = NSLocalizedString("NovelDetailViewController_NovelUpdateCheck_SwitchRowTitle", comment: "この小説の更新確認を行わない")
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.value = !(outerNovelAttribute.isNeedCheckUpdate ?? false)
                }.onChange({ (row) in
                    guard let value = row.value else { return }
                    _ = NovelSpeakerUtility.UpdateOuterNovelFileAttirbuteOnlyNeedCheckUpdate(novelID: novelID, isNeedCheckUpdate: value ? false : true)
                })
            }
            settingSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_CreateSpeechModFromRubyButtonTitle", comment: "ルビから読みの修正を作る")
                $0.cell.textLabel?.numberOfLines = 0
            }.onCellSelection({ [weak self] (_, _) in
                guard let self = self else { return }
                let nextViewController = RubyNotationSpeechModCreateViewController()
                nextViewController.novelID = self.novelID
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            settingSection <<< ButtonRow() {
                $0.title = NSLocalizedString("NovelDetailViewController_AddToFolderButtonTitle", comment: "フォルダへ分類")
            }.onCellSelection({ (_, _) in
                let nextViewController = AssignNovelFolderViewController()
                nextViewController.targetNovelID = self.novelID
                self.navigationController?.pushViewController(nextViewController, animated: true)
            }).cellUpdate({ (cell, button) in
                cell.textLabel?.textAlignment = .left
                cell.accessoryType = .disclosureIndicator
                cell.editingAccessoryType = cell.accessoryType
                cell.textLabel?.textColor = nil
            })
            settingSection <<< SwitchRow() { (row) in
                row.value = globalState.novelLikeOrder.contains(novelID)
                row.title = NSLocalizedString("NovelDetailViewController_LikeLevelSwitchRowTitle", comment: "お気に入り")
            }.onChange({ (row) in
                RealmUtil.Write(block: { (realm) in
                    guard let value = row.value, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    if value {
                        if globalState.novelLikeOrder.contains(self.novelID) == false {
                            globalState.novelLikeOrder.append(self.novelID)
                        }
                    }else{
                        if let index = globalState.novelLikeOrder.index(of: self.novelID) {
                            globalState.novelLikeOrder.remove(at: index)
                        }
                    }
                })
            })

            form +++ settingSection
        }
    }

    // MARK: - Navigation

    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        if segue.identifier == "EditUserTextSegue" {
            if let nextViewController = segue.destination as? EditBookViewController {
                nextViewController.targetNovelID = self.novelID
            }
        }else if segue.identifier == "speechModSettingSegue" {
            guard let nextViewController = segue.destination as? SpeechModSettingsTableViewControllerSwift, self.novelID.count > 0 else { return }
            nextViewController.targetNovelID = self.novelID
        }
    }
}
