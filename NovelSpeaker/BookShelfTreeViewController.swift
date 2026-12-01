//
//  BookShelfTreeViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2024/06/22.
//  Copyright © 2024 IIMURA Takuji. All rights reserved.
//

import Foundation
import UIKit
import RealmSwift
import Eureka

enum BookShelfSelectionState {
    case unselected
    case partiallySelected
    case fullySelected
}

class BookShelfRATreeViewCellData {
    public var novelID:String?
    public var childrens:[BookShelfRATreeViewCellData]?
    public var title:String?
    var isExpanded: Bool = false
    weak var parentNode: BookShelfRATreeViewCellData?
    var selectionState: BookShelfSelectionState = .unselected
    
    var labelText: String {
        get {
            return title ?? "-"
        }
    }
    
    var childNodeCount: Int {
        get {
            return childrens?.count ?? 0
        }
    }
    func addChild(_ child: BookShelfRATreeViewCellData) {
        if childrens == nil {
            childrens = [child]
        }else{
            childrens?.append(child)
        }
        child.parentNode = self
    }
    
    func updateSelectionState() {
        if childrens?.isEmpty ?? true {
            return
        }
        
        let selectedCount = childrens?.filter { $0.selectionState == .fullySelected }.count ?? -1
        if selectedCount == childrens?.count {
            selectionState = .fullySelected
        } else if selectedCount > 0 {
            selectionState = .partiallySelected
        } else {
            selectionState = .unselected
        }
    }
    
    func toggleSelection() {
        switch selectionState {
        case .unselected, .partiallySelected:
            selectionState = .fullySelected
            childrens?.forEach { $0.selectionState = .fullySelected }
        case .fullySelected:
            selectionState = .unselected
            childrens?.forEach { $0.selectionState = .unselected }
        }
    }
}

func == (lhs: BookShelfRATreeViewCellData, rhs: BookShelfRATreeViewCellData) -> Bool {
    if lhs.novelID == rhs.novelID && lhs.title == rhs.title {
        if lhs.childrens == nil && rhs.childrens == nil {
            return true
        }
        if let lhsc = lhs.childrens, let rhsc = rhs.childrens {
            if lhsc == rhsc {
                return true
            }
        }
    }
    return false
}
extension BookShelfRATreeViewCellData: Equatable {}

class BookShelfTreeViewController:UITableViewController, RealmObserverResetDelegate {
    var displayDataArray : [BookShelfRATreeViewCellData] = [];
    var showCheckboxes: Bool = false  // チェックボックスの表示/非表示を制御
    var searchText:String? = nil
    var searchButton:MaxWidthButton = MaxWidthButton()
    var switchFolderButton:UIButton = UIButton()
    var iCloudPullButton:UIButton = UIButton()
    var iCloudPushButton:UIButton = UIButton()
    var stopDownloadButton:UIButton = UIButton()
    var resumeSpeechFloatingButton:FloatingButton? = nil
    var toggleCheckboxButton:UIButton = UIButton()
    var nextViewStoryID: String?
    var isNextViewNeedResumeSpeech:Bool = false
    var isNextViewNeedUpdateReadDate:Bool = true
    var multiSelectFloatingViewController:FloatingWindowViewController!
    var editToggleButton: UIButton = UIButton()
    
    var novelArrayNotificationToken : NotificationToken? = nil
    var globalStateNotificationToken: NotificationToken? = nil
    var novelTagNotificationToken : NotificationToken? = nil
    
    let multiSelectMenuView = DynamicHorizontalStackView()
    
    var isUpperRightButtonsChanged:Bool = true

    static var instance:BookShelfTreeViewController? = nil
    override func viewDidLoad() {
        super.viewDidLoad()
        multiSelectFloatingViewController = FloatingWindowViewController()
        setupMultiSelectMenuView()
        updateMultiSelectHeaderVisibility(isHeaderVisible: false)
        BookShelfTreeViewController.instance = self
        StoryHtmlDecoder.shared.LoadSiteInfoIfNeeded()

        tableView.register(UINib(nibName: BookShelfTreeViewCell.id, bundle: nil), forCellReuseIdentifier: String(describing: BookShelfTreeViewCell.self))

        // このタイミングで StorySpeaker のインスタンスを作っておきます。
        // Realm observe が走るので、main thread で作っておかねばならぬらしい(´・ω・`)
        _ = StorySpeaker.shared
        
        self.title = NSLocalizedString("BookShelfRATreeViewController_Title", comment: "本棚")
        
        // 編集ボタン等を配置
        self.searchButton = MaxWidthButton(type: .system)
        self.searchButton.addTarget(self, action: #selector(searchButtonClicked), for: .touchUpInside)
        self.searchButton.setTitle(NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索"), for: .normal)
        self.searchButton.titleLabel?.lineBreakMode = .byTruncatingTail
        self.searchButton.titleLabel?.adjustsFontSizeToFitWidth = false
        self.searchButton.translatesAutoresizingMaskIntoConstraints = false
        //self.searchButton = UIBarButtonItem.init(title: NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索"), style: .plain, target: self, action: #selector(searchButtonClicked))
        self.switchFolderButton = self.createBarButtonItem(image: UIImage(systemName: "rectangle.expand.vertical"), action: #selector(switchFolderButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfRATreeViewController_SwitchFolderButton_VoiceOverTitle", comment: "フォルダ開閉"))
        self.editToggleButton =  {
            let button = UIButton(type: .system)
            button.addTarget(self.editButtonItem.target,
                             action: self.editButtonItem.action!,
                             for: .touchUpInside)
            return button
        }()

        self.assinButtons()
        self.updateEditButtonTitle()

        if NiftyUtility.IsVersionUped() {
            showVersionUpNotice()
            NiftyUtility.UpdateCurrentVersionSaveData()
        }
        RealmUtil.RealmBlock { (realm) -> Void in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm), let novel = RealmGlobalState.GetLastReadNovel(realm: realm), globalState.isOpenRecentNovelInStartTime {
                self.pushNextView(novelID: novel.novelID, isNeedSpeech: false, isNeedUpdateReadDate: false)
            }
        }
        
        // reloadAllDataAndScrollToCurrentReadingContent() がかなり時間かかる場合があるので、
        // 初期値を置いてからロードは別threadでやらせます。
        // ここで時間を取られて起動に時間がかかったとみなされてシステムから殺されるという挙動が確認されたための対処になります。
        do {
            let dummyCell = BookShelfRATreeViewCellData()
            dummyCell.childrens = nil
            dummyCell.novelID = nil
            dummyCell.title = NSLocalizedString("BookShelfRATreeViewController_InitialDummyCellTitle", comment: "本棚の小説を読み込んでいます……")
            self.displayDataArray = [
                dummyCell
            ]
            DispatchQueue.main.async {
                self.tableView.reloadData()
                self.tableView.layoutIfNeeded()
                // UIView.animate(...) で括るのは止めて、以前動いていたパターンに置き換えておきます。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.reloadAllDataAndScrollToCurrentReadingContent()
                }
            }
        }

        NiftyUtility.CheckNewImportantImformation(hasNewInformationAlive: { (text) in
            if text.count > 0 {
                DispatchQueue.main.async {
                    if let item = self.tabBarController?.tabBar.items?[3] {
                        item.badgeValue = "!"
                    }
                }
            }
        }) {
            // nothing to do.
        }
        
        #if !targetEnvironment(macCatalyst)
        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(refreshControlValueChangedEvent), for: .valueChanged)
        self.refreshControl = refreshControl
        #endif
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        registObserver()
        registNotificationCenter()

        // VoiceOver の ON/OFF を受け取って右上・左上のボタン配置をゴニョる
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            self.assinButtons()
        }
    }
    
    deinit {
        self.unregistNotificationCenter()
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.HighlightCurrentReadingNovel(doScroll: false)
        self.assignCloudPullPushButtonStatus()

        self.navigationController?.navigationBar.backgroundColor = UIColor.clear
        /*let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.backgroundColor = .clear
        appearance.shadowColor = .clear

        navigationController?.navigationBar.standardAppearance = appearance
        navigationController?.navigationBar.scrollEdgeAppearance = appearance
        navigationController?.navigationBar.compactAppearance = appearance*/
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.upperRightEdgeProbe.restartAfterExternalEvent()
        self.upperLeadingProbe.restartAfterExternalEvent()
        self.invalidateUpperButtonLayout()
        self.assinButtons()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if let floatingButton = self.resumeSpeechFloatingButton {
            floatingButton.hide()
            self.resumeSpeechFloatingButton = nil
        }
        if self.showCheckboxes {
            self.toggleCheckboxes()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        self.assinButtons()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Dispose of any resources that can be recreated.
    }
    
    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        // Get the new view controller using segue.destinationViewController.
        // Pass the selected object to the new view controller.
        if segue.identifier == "bookShelfToReaderSegue" {
            if let nextViewController = segue.destination as? SpeechViewController {
                nextViewController.storyID = nextViewStoryID
                nextViewController.isNeedResumeSpeech = isNextViewNeedResumeSpeech
                nextViewController.isNeedUpdateReadDate = isNextViewNeedUpdateReadDate
            }
        }else if segue.identifier == "bookShelfToWebViewReaderSegue"{
            if let nextViewController = segue.destination as? WebSpeechViewController {
                nextViewController.targetStoryID = nextViewStoryID
                nextViewController.isNeedResumeSpeech = isNextViewNeedResumeSpeech
                nextViewController.isNeedUpdateReadDate = isNextViewNeedUpdateReadDate
            }
        }
    }
    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        updateEditButtonTitle()
    }
    
    override func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        var num = 0
        for node in displayDataArray {
            num += 1
            if node.isExpanded {
                num += node.childNodeCount
            }
        }
        return num
    }
    
    private func updateEditButtonTitle() {
        let title = isEditing ? NSLocalizedString("BookShelfTreeViewController_EditToggleButton_Done", comment: "完了") : NSLocalizedString("BookShelfTreeViewController_EditToggleButton_Edit", comment: "編集")
        editToggleButton.setTitle(title, for: .normal)
        self.assignRightBarButtons()
    }

    func createBarButtonItem(image: UIImage?, action: Selector, accessibilityLabel: String) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(image, for: .normal)
        button.addTarget(self, action: action, for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.accessibilityLabel = accessibilityLabel
        let widthConstraint = button.widthAnchor.constraint(equalToConstant: 28)
        widthConstraint.priority = UILayoutPriority(999) // 1000未満にする
        let heightConstraint = button.heightAnchor.constraint(equalToConstant: 28)
        heightConstraint.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            widthConstraint,
            heightConstraint
        ])
        return button
    }
    
    func getNode(indexPath: IndexPath) -> (BookShelfRATreeViewCellData, Int)? {
        var num = 0
        for node in displayDataArray {
            if indexPath.row == num {
                return (node, 0)
            }
            num += 1
            if node.isExpanded {
                let target = indexPath.row - num
                if node.childNodeCount > target, let childrens = node.childrens {
                    return (childrens[target], 1)
                }
                num += node.childNodeCount
            }
        }
        return nil
    }
    func getIndexPath(node:BookShelfRATreeViewCellData) -> IndexPath? {
        var num = 0
        for folderNode in displayDataArray {
            if folderNode === node {
                return IndexPath(row: num, section: 0)
            }
            num += 1
            if folderNode.isExpanded, let childrens = folderNode.childrens {
                for novelNode in childrens {
                    if novelNode === node {
                        return IndexPath(row: num, section: 0)
                    }
                    num += 1
                }
            }
        }
        return nil
    }
    func searchIndexPathFor(novelID:String) -> IndexPath? {
        var num = 0
        for folderNode in displayDataArray {
            if folderNode.novelID == novelID {
                return IndexPath(row: num, section: 0)
            }
            num += 1
            if folderNode.isExpanded, let childrens = folderNode.childrens {
                for novelNode in childrens {
                    if novelNode.novelID == novelID {
                        return IndexPath(row: num, section: 0)
                    }
                    num += 1
                }
            }
        }
        return nil
    }
    func searchFolderIndexPathFor(title:String) -> IndexPath? {
        var num = 0
        for folderNode in displayDataArray {
            if folderNode.childrens != nil && folderNode.title == title {
                return IndexPath(row: num, section: 0)
            }
            num += 1
            if folderNode.isExpanded, let childrens = folderNode.childrens {
                num += childrens.count
            }
        }
        return nil
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let cell = tableView.dequeueReusableCell(withIdentifier: String(describing: BookShelfTreeViewCell.self)) as? BookShelfTreeViewCell else {
            fatalError()
        }
        guard let (item, indentLevel) = getNode(indexPath: indexPath) else { return cell }
        cell.checkboxTapHandler = { [weak self] in
            self?.checkboxTapped(for: indexPath)
        }
        
        RealmUtil.RealmBlock { (realm) -> Void in
            if let novelID = item.novelID, let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                let likeLevel = RealmGlobalState.GetInstanceWith(realm: realm)?.calcLikeLevel(novelID: novelID) ?? 0
                cell.cellSetup(novel: novel, treeLevel: indentLevel, likeLevel: likeLevel, showCheckbox: self.showCheckboxes, checkboxState: item.selectionState)
            }else if var title = item.title {
                func getChildNovelIDs(itemArray:[BookShelfRATreeViewCellData]) -> [String] {
                    var childrenArray:[String] = []
                    for child in itemArray {
                        if let novelID = child.novelID {
                            childrenArray.append(novelID)
                        }else if let childrens = child.childrens{
                            childrenArray.append(contentsOf: getChildNovelIDs(itemArray: childrens))
                        }
                    }
                    return childrenArray
                }
                let childrenIDArray:[String]
                if let childrens = item.childrens {
                    childrenIDArray = getChildNovelIDs(itemArray: childrens)
                    title += "(\(childrenIDArray.count))"
                }else{
                    childrenIDArray = []
                }
                cell.cellSetup(title: title, treeLevel: indentLevel, watchNovelIDArray: childrenIDArray, showCheckbox: self.showCheckboxes, checkboxState: item.selectionState)
            }
        }
        
        return cell
    }
    
    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        let isDeleteBlockOnBookshelfTreeView = RealmUtil.RealmBlock { realm -> Bool in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return false }
            return globalState.IsNeedConfirmDeleteBook && globalState.isDeleteBlockOnBookshelfTreeView
        }
        if isDeleteBlockOnBookshelfTreeView { return false }
        guard let (node, _) = getNode(indexPath: indexPath) else { return false }
        if let novelID = node.novelID {
            return RealmUtil.RealmBlock { (realm) -> Bool in
                let likeLevel = RealmGlobalState.GetInstanceWith(realm: realm)?.calcLikeLevel(novelID: novelID) ?? 0
                return likeLevel <= 0
            }
        }
        return false
    }
    
    func deleteNovel(item: BookShelfRATreeViewCellData, indexPath: IndexPath, novelID: String) {
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogNoButton(
                viewController: self,
                title: NSLocalizedString("BookShelfRATreeViewController_NovelDeletingTitle", comment: "小説を削除しています……"),
                message: nil,
                completion: { (dialog) in
                DispatchQueue.main.async {
                    RealmUtil.Write(withoutNotifying: [self.novelArrayNotificationToken]) { (realm) in
                        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                            novel.delete(realm: realm)
                        }
                    }
                    item.parentNode?.childrens?.removeAll(where: {$0.novelID == novelID})
                    self.displayDataArray.removeAll(where: {$0.novelID == novelID})
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false) {
                            self.tableView.beginUpdates()
                            self.tableView.deleteRows(at: [indexPath], with: .automatic)
                            self.tableView.endUpdates()
                        }
                    }
                }
            })
        }
    }

    // 削除されたりした時に呼ばれるぽい
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        if editingStyle == .delete {
            if let (node, _) = getNode(indexPath: indexPath), let novelID = node.novelID {
                let title = node.title ?? "-"
                let isNeedCheckDelete = RealmUtil.RealmBlock { realm -> Bool in
                    RealmGlobalState.GetInstanceWith(realm: realm)?.IsNeedConfirmDeleteBook ?? false
                }
                if isNeedCheckDelete {
                    NiftyUtility.EasyDialogTwoButton(viewController: self, title: NSLocalizedString("BookShelfTableViewController_WarningForDeleteBookTitle", comment: "本の削除"), message: NSLocalizedString("BookShelfTableViewController_WarningDeleteBookMessage", comment: "本を削除しますか？\n") + title, button1Title: nil, button1Action: nil, button2Title: NSLocalizedString("BookShelfTableViewController_WarningDeleteBookOKButtonTitle", comment: "削除"), button2Action: {
                        self.deleteNovel(item: node, indexPath: indexPath, novelID: novelID)
                    })
                }else{
                    deleteNovel(item: node, indexPath: indexPath, novelID: novelID)
                }
            }
        }
    }
    
    func countAndUpdateMultiSelectFloatingViewControllerSelectCount() {
        DispatchQueue.global(qos: .userInteractive).async {
            func countCheckedNovel(targets:[BookShelfRATreeViewCellData]) -> Int {
                var count = 0
                for target in targets {
                    if target.novelID != nil {
                        if target.selectionState == .fullySelected {
                            count += 1
                        }
                        continue
                    }
                    if let childrens = target.childrens {
                        count += countCheckedNovel(targets: childrens)
                    }
                }
                return count
            }
            let checkedNovelCount = countCheckedNovel(targets: self.displayDataArray)
            self.updateMultiSelectViewSelectCount(selectCount: checkedNovelCount)
            DispatchQueue.main.async {
                //self.multiSelectFloatingViewController.setButtonState(identity: "actionButton", isEnabled: checkedNovelCount > 0)
                //self.multiSelectFloatingViewController.setButtonState(identity: "clearButton", isEnabled: checkedNovelCount > 0)
                self.multiSelectMenuView.setButtonEnabled(identifier: "actionButton", isEnabled: checkedNovelCount > 0)
                self.multiSelectMenuView.setButtonEnabled(identifier: "clearButton", isEnabled: checkedNovelCount > 0)
            }
        }
    }
    
    func checkboxTapped(for indexPath: IndexPath) {
        guard let (node, _) = getNode(indexPath: indexPath) else { return }
        
        node.toggleSelection()
        updateParentSelectionStates(for: node)
        tableView.reloadData()
        countAndUpdateMultiSelectFloatingViewControllerSelectCount()
    }
    
    @objc func downloadStatusButtonTapped() {
        // TODO: 現在これで取得できるのは Queue に入っているものだけなので、ダウンロード中のものが確認できないためこのままでは駄目です。
        var summary = NovelDownloadQueue.shared.GetCurrentDownloadStatusSummary()
        if summary.count <= 0 {
            summary = NSLocalizedString("BookShelfTreeViewController_downloadStatusBarButtonTapped_no_download_found", comment: "ダウンロードは実行されていませんでした。")
        }
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: summary, buttonTitle: nil, buttonAction: nil)
        }
    }
    
    func setupMultiSelectMenuView() {
        multiSelectMenuView.backgroundColor = .systemGray6
        multiSelectMenuView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(multiSelectMenuView)
        
        NSLayoutConstraint.activate([
            multiSelectMenuView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            multiSelectMenuView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            multiSelectMenuView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
        ])
        
        multiSelectMenuView.addButton(identifier: "backButton", title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_BackNormalModeButtonLabel", comment: "＜ 戻る")) {
            self.toggleCheckboxes()
        }
        multiSelectMenuView.addButton(identifier: "clearButton", title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_ClearButtonLabel", comment: "クリア")) {
            DispatchQueue.global(qos: .userInteractive).async {
                func uncheckSelected(targetArray: [BookShelfRATreeViewCellData]) {
                    for target in targetArray {
                        target.selectionState = .unselected
                        if let childrens = target.childrens {
                            uncheckSelected(targetArray: childrens)
                        }
                    }
                }
                uncheckSelected(targetArray: self.displayDataArray)
                self.countAndUpdateMultiSelectFloatingViewControllerSelectCount()
                DispatchQueue.main.async {
                    self.tableView.reloadData()
                }
            }
        }
        multiSelectMenuView.addButton(identifier: "actionButton", title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_SelectFunctionButtonLabel", comment: "操作▼")) {
            self.actionMultiSelectedNovels()
        }
        multiSelectMenuView.addLabel(identifier: "stateLabel", text: String(format: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_StateLabel", comment: "選択数: %@"), "-"))
        //multiSelectFloatingViewController.addTextField(placeholder: "ここに入力してください", identity: "textField")
        self.countAndUpdateMultiSelectFloatingViewControllerSelectCount()
    }
    
    private func updateMultiSelectHeaderVisibility(isHeaderVisible: Bool) {
        DispatchQueue.main.async {
            let currentTopInset = self.tableView.contentInset.top
            UIView.animate(withDuration: 0.3) {
                let newHeight:CGFloat
                if isHeaderVisible {
                    newHeight = self.multiSelectMenuView.showView()
                }else{
                    _ = self.multiSelectMenuView.hideView()
                    newHeight = 0
                }
                let newInset = UIEdgeInsets(top: newHeight, left: 0, bottom: 0, right: 0)
                self.tableView.contentInset = newInset
                self.tableView.scrollIndicatorInsets = newInset
                var heightDifference = currentTopInset - newHeight
                // TODO: なんでこれが必要になるのかよくわからん……
                // でもこれをしておかないと一番上の状態で multiSelectHeaderView を消すと一番上の表示が見切れてしまう。(´・ω・`)
                if newHeight == 0 && self.tableView.contentOffset.y < heightDifference*(-2) {
                    heightDifference = 0
                }
                let currentOffset = self.tableView.contentOffset
                let newOffset = CGPoint(x: currentOffset.x, y: currentOffset.y + heightDifference)
                self.tableView.setContentOffset(newOffset, animated: true)
                
                self.view.layoutIfNeeded()
            }
        }
    }
    
    func updateMultiSelectViewSelectCount(selectCount: Int) {
        DispatchQueue.main.async {
            let format = NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_StateLabel", comment: "選択数: %@")
            let formatedCount = String.localizedStringWithFormat("%d", selectCount)
            let text = String(format: format, formatedCount)
            if self.multiSelectFloatingViewController.isFloatingWindowOpened {
                //self.multiSelectFloatingViewController.setLabelText(identity: "stateLabel", text: text)
            }
            self.multiSelectMenuView.updateLabelText(identifier: "stateLabel", text: text)
        }
    }
    
    func initMultiSelectFloatingWindow() {
        multiSelectFloatingViewController.addButton(title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_BackNormalModeButtonLabel", comment: "＜ 戻る"), identity: "backButton") {
            self.toggleCheckboxes()
        }
        multiSelectFloatingViewController.addButton(title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_ClearButtonLabel", comment: "クリア"), identity: "clearButton") {
            DispatchQueue.global(qos: .userInteractive).async {
                func uncheckSelected(targetArray: [BookShelfRATreeViewCellData]) {
                    for target in targetArray {
                        target.selectionState = .unselected
                        if let childrens = target.childrens {
                            uncheckSelected(targetArray: childrens)
                        }
                    }
                }
                uncheckSelected(targetArray: self.displayDataArray)
                self.countAndUpdateMultiSelectFloatingViewControllerSelectCount()
                DispatchQueue.main.async {
                    self.tableView.reloadData()
                }
            }
        }
        multiSelectFloatingViewController.addButton(title: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_SelectFunctionButtonLabel", comment: "操作▼"), identity: "actionButton") {
            self.actionMultiSelectedNovels()
        }
        multiSelectFloatingViewController.addLabel(text: String(format: NSLocalizedString("BookShelfTreeViewController_MultiSelectFloatingViewController_StateLabel", comment: "選択数: %@"), "-"), identity: "stateLabel")
        //multiSelectFloatingViewController.addTextField(placeholder: "ここに入力してください", identity: "textField")
        self.countAndUpdateMultiSelectFloatingViewControllerSelectCount()
    }
    
    func updateChecboxButtonImage() {
        if showCheckboxes {
            //multiSelectFloatingViewController.showFloatingWindow(in: NiftyUtility.toplevelViewController ?? self.parent ?? self, yPositionFactor: 0.1)
            //initMultiSelectFloatingWindow()
            updateMultiSelectHeaderVisibility(isHeaderVisible: true)
            self.toggleCheckboxButton.setImage(UIImage(systemName: "checkmark.square.fill"), for: .normal)
        }else{
            //multiSelectFloatingViewController.closeFloatingWindow()
            updateMultiSelectHeaderVisibility(isHeaderVisible: false)
            self.toggleCheckboxButton.setImage(UIImage(systemName: "checkmark.square"), for: .normal)
        }
    }

    func toggleCheckboxes() {
        showCheckboxes.toggle()
        updateChecboxButtonImage()
        updateToggleStateForVisibleCells()
    }
    
    func RunFolderManagePopupView(checkedFolder2NovelIDMap: [String:[String]], novelIDTitleMap: [String:String], checkedNovelIDArray: [String]) {
        var folder2NovelIDMap:[String:[String]] = [:]
        func getFolderImageSystemName(folderName:String) -> String {
            let targetFolderNovelIDSet = Set(folder2NovelIDMap[folderName] ?? [])
            let checkedNovelIDSet = Set(checkedNovelIDArray)
            let and = targetFolderNovelIDSet.intersection(checkedNovelIDSet)
            if and.count == 0 {
                return "square"
            }
            if checkedNovelIDArray.count == and.count {
                return "checkmark.square"
            }
            return "minus.square"
        }
        // フォルダへの登録や登録解除を行います。
        // 登録されていない状態では以前の状態に戻します。
        // 単純に追加登録や削除をしてしまうとフォルダ内の順番がおかしくなるので注意してください
        func loopFolderAssign(folderName:String, completion:(()->Void)?) {
            switch getFolderImageSystemName(folderName: folderName) {
            case "checkmark.square":
                // 全てが選択されているのなら、選択を外す
                DispatchQueue.global(qos: .userInitiated).async {
                    RealmUtil.Write { realm in
                        RealmNovelTag.UnrefFor(realm: realm, name: folderName, type: RealmNovelTag.TagType.Folder, novelIDArray: checkedNovelIDArray)
                    }
                    folder2NovelIDMap[folderName] = (firstTimeFolder2NovelIDMap[folderName] ?? folder2NovelIDMap[folderName] ?? []).filter({!checkedNovelIDArray.contains($0)})
                    completion?()
                }
                break
            case "square":
                // 空の場合は初期状態に戻す
                guard let newValue = firstTimeFolder2NovelIDMap[folderName] else { return }
                // ただし、初期状態が未選択だった場合は単に追加する必要があります。
                // 単に追加するのは "minus.square" と同じ処理なので fallthrough します。
                let firstFolderNovelIDSet = Set(firstTimeFolder2NovelIDMap[folderName] ?? [])
                let checkedNovelIDSet = Set(checkedNovelIDArray)
                if checkedFolder2NovelIDMap[folderName]?.count ?? 0 > 0 || !firstFolderNovelIDSet.intersection(checkedNovelIDSet).isEmpty {
                    DispatchQueue.global(qos: .userInitiated).async {
                        RealmUtil.Write { realm in
                            RealmNovelTag.OverrideTagLinkedNovelIDArray(realm: realm, name: folderName, novelIDArray: newValue, type: RealmNovelTag.TagType.Folder)
                        }
                        folder2NovelIDMap[folderName] = newValue
                        completion?()
                    }
                    break
                }
                fallthrough
            case "minus.square":
                fallthrough
            default:
                // 一部が登録されているのであれば、残りを追加する形で登録します
                DispatchQueue.global(qos: .userInitiated).async {
                    guard var newValue = firstTimeFolder2NovelIDMap[folderName] else { return }
                    newValue.append(contentsOf: checkedNovelIDArray.filter({!newValue.contains($0)}))
                    RealmUtil.Write { realm in
                        RealmNovelTag.AddTag(realm: realm, name: folderName, novelIDArray: newValue, type: RealmNovelTag.TagType.Folder)
                    }
                    folder2NovelIDMap[folderName] = newValue
                    completion?()
                }
                break
            }
        }
        func addButton(title:String, section: Section, process:((_ cell:ButtonCellOf<String>)->Void)?) {
            section <<< ButtonRow() {
                $0.title = title
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.accessibilityTraits = .button
                $0.cell.imageView?.image = UIImage(systemName: getFolderImageSystemName(folderName: title))
            }.onCellSelection({ cell, row in
                process?(cell)
            })
        }
        RealmUtil.RealmBlock { realm in
            guard let folderArray = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Folder) else { return }
            for folder in folderArray {
                folder2NovelIDMap[folder.name] = Array(folder.targetNovelIDArray)
            }
        }
        let firstTimeFolder2NovelIDMap = folder2NovelIDMap
        EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: { epvc in
            let section = Section(NSLocalizedString("BookShelfTreeViewController_checkboxselected_AssignFolder_MenuTitle", comment: "追加・削除対象のフォルダ"))
            let folderNames = RealmUtil.RealmBlock { realm -> [String] in
                guard let tags = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Folder) else { return [] }
                return Array(tags.map({$0.name}))
            }
            for name in folderNames.sorted(by: {$0 < $1}) {
                addButton(title: name, section: section) { cell in
                    loopFolderAssign(folderName: name) {
                        DispatchQueue.main.async {
                            cell.imageView?.image = UIImage(systemName: getFolderImageSystemName(folderName: name))
                        }
                    }
                }
            }
            epvc.form +++ section
            let closeSection = Section ()
            closeSection <<< ButtonRow() {
                $0.title = NSLocalizedString("Close_button", comment: "Close")
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.accessibilityTraits = .button
            }.onCellSelection({ cell, row in
                epvc.close(animated: true, completion: nil)
            })
            epvc.form +++ closeSection
            let novelSection = Section(NSLocalizedString("BookShelfTreeViewController_checkboxselected_targetTitles_section", comment: "対象の小説") + "(\(checkedFolder2NovelIDMap.map({$0.value.count}).reduce(0, {$0 + $1})))")
            for (folderName, novelIDArray) in checkedFolder2NovelIDMap {
                for novelID in novelIDArray {
                    let novelTitle = novelIDTitleMap[novelID]
                    novelSection <<< LabelRow() {
                        $0.title = "\(folderName) / \(novelTitle ?? "-")"
                        $0.cell.textLabel?.numberOfLines = 0
                        $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                    }
                }
            }
            epvc.form +++ novelSection
            epvc.willDisappear = {
                for topNode in self.displayDataArray {
                    topNode.updateSelectionState()
                }
            }
        }, parentViewController: self, animated: true, completion: nil)
    }
    
    func actionMultiSelectedNovels() {
        // チェックボックスが表示されていて、チェックされているものがあるのなら、それらに対してなにかをする
        var checkedNovelIDArray:[String] = []
        var novelIDTitleMap:[String:String] = [:]
        var checkedFolder2NovelIDMap:[String:[String]] = [:]
        for topNode in self.displayDataArray {
            if topNode.selectionState != .unselected, let childrens = topNode.childrens {
                let folderName = topNode.title ?? "-"
                checkedFolder2NovelIDMap[folderName] = []
                for childNode in childrens {
                    if childNode.selectionState == .fullySelected, let novelID = childNode.novelID {
                        checkedFolder2NovelIDMap[folderName]?.append(novelID)
                        checkedNovelIDArray.append(novelID)
                        if let title = childNode.title {
                            novelIDTitleMap[novelID] = title
                        }
                    }
                }
            }
            if topNode.selectionState == .fullySelected, let novelID = topNode.novelID {
                checkedNovelIDArray.append(novelID)
                if let title = topNode.title {
                    novelIDTitleMap[novelID] = title
                }
            }
        }
        if checkedNovelIDArray.count > 0 {
            DispatchQueue.global(qos: .userInteractive).async {
                DispatchQueue.main.async {
                    func AddNovelUpdateCheckButton(buttonSection:Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_QueueNovelUpdateCheck",
                                comment: "更新確認を行う"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: true) {
                                self.addQueueToNovelDownload(novelIDArray: checkedNovelIDArray)
                            }
                        })
                    }
                    func AddStopUpdateCheckButton(buttonSection:Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_StopUpdateCheck",
                                comment: "更新を確認しないよう設定する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({
                            cell,
                            row in
                            epvc.close(animated: false,
                                       completion: {
                                NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: String(format: NSLocalizedString("BookShelfTreeViewController_checkboxselected_StopUpdateCheck_working", comment: "%d件の小説の更新確認を停止しています"), checkedNovelIDArray.count)) { dialog in
                                    DispatchQueue.global(qos: .userInitiated).async {
                                        RealmUtil.Write { realm in
                                            for novelID in novelIDTitleMap.keys {
                                                if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                                                    novel.isNotNeedUpdateCheck = true
                                                    realm.add(novel, update: .modified)
                                                }
                                            }
                                        }
                                        DispatchQueue.main.async {
                                            dialog.dismiss(animated: false) {
                                                NiftyUtility.EasyDialogMessageDialog(
                                                    viewController: self,
                                                    message: String(format: NSLocalizedString(
                                                        "BookShelfTreeViewController_checkboxselected_StopUpdateCheck_done_mesage",
                                                        comment: "%d件の小説で更新確認を行わないように設定しました"
                                                    ), checkedNovelIDArray.count)
                                                )
                                            }
                                        }
                                    }
                                }
                            })
                        })
                    }
                    func AddEnableUpdateCheckButton(buttonSection:Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_EnableUpdateCheck",
                                comment: "更新を確認するよう設定する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false, completion: {
                                NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: String(format: NSLocalizedString("BookShelfTreeViewController_checkboxselected_EnableUpdateCheck_working", comment: "%d件の小説の更新確認を有効にしています"), checkedNovelIDArray.count)) { dialog in
                                    DispatchQueue.global(qos: .userInitiated).async {
                                        RealmUtil.Write { realm in
                                            for novelID in novelIDTitleMap.keys {
                                                if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                                                    novel.isNotNeedUpdateCheck = false
                                                    realm.add(novel, update: .modified)
                                                }
                                            }
                                        }
                                        DispatchQueue.main.async {
                                            dialog.dismiss(animated: false) {
                                                NiftyUtility.EasyDialogMessageDialog(
                                                    viewController: self,
                                                    message: String(format: NSLocalizedString(
                                                        "BookShelfTreeViewController_checkboxselected_EnableUpdateCheck_done_mesage",
                                                        comment: "%d件の小説で更新確認を行うように設定しました"
                                                    ), checkedNovelIDArray.count)
                                                )
                                            }
                                        }
                                    }
                                }
                            })
                        })
                    }
                    func AddEnableLikeCheckButton(buttonSection: Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_EnableLikeCheck",
                                comment: "お気に入りに登録する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false, completion: {
                                NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: String(format: NSLocalizedString("BookShelfTreeViewController_checkboxselected_EnableLikeCheck_working", comment: "%d件をお気に入りに登録中"), checkedNovelIDArray.count)) { dialog in
                                    DispatchQueue.global(qos: .userInitiated).async {
                                        RealmUtil.Write { realm in
                                            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                                            for novelID in novelIDTitleMap.keys {
                                                if globalState.novelLikeOrder.contains(novelID) == false {
                                                    globalState.novelLikeOrder.append(novelID)
                                                }
                                            }
                                        }
                                        DispatchQueue.main.async {
                                            dialog.dismiss(animated: false) {
                                                NiftyUtility.EasyDialogMessageDialog(
                                                    viewController: self,
                                                    message: String(format: NSLocalizedString(
                                                        "BookShelfTreeViewController_checkboxselected_EnableLikeCheck_done_mesage",
                                                        comment: "%d件の小説をお気に入りに設定しました"
                                                    ), checkedNovelIDArray.count)
                                                )
                                            }
                                        }
                                    }
                                }
                            })
                        })
                    }
                    func AddDisableLikeCheckButton(buttonSection: Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_DisableLikeCheck",
                                comment: "お気に入り登録を外す"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: true, completion: {
                                DispatchQueue.global(qos: .userInitiated).async {
                                    RealmUtil.Write { realm in
                                        guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                                        for novelID in novelIDTitleMap.keys {
                                            if let index = globalState.novelLikeOrder.index(of: novelID) {
                                                globalState.novelLikeOrder.remove(at: index)
                                            }
                                        }
                                    }
                                    DispatchQueue.main.async {
                                        NiftyUtility.EasyDialogMessageDialog(
                                            viewController: self,
                                            message: String(format: NSLocalizedString(
                                                "BookShelfTreeViewController_checkboxselected_DisableLikeCheck_done_mesage",
                                                comment: "%d件の小説をお気に入りから外しました"
                                            ), checkedNovelIDArray.count)
                                        )
                                    }
                                }
                            })
                        })
                    }
                    func AddAssignFolderButton(buttonSection: Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_AssignFolder",
                                comment: "フォルダへ追加・削除する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false) {
                                self.RunFolderManagePopupView(checkedFolder2NovelIDMap: checkedFolder2NovelIDMap, novelIDTitleMap: novelIDTitleMap, checkedNovelIDArray: checkedNovelIDArray)
                            }
                        })
                    }
                    func AddAssignUniqueSpeechModButton(buttonSection: Section, epvc: EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_AssignUniqueSpeechMod",
                                comment: "小説用の読みの修正に追加・削除する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false, completion: {
                                EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: { epvc in
                                    func getSpeechModCheckSystemIconName(speechMod:ThreadSafeReference<RealmSpeechModSetting>, novelIDArray:[String]) -> String {
                                        return RealmUtil.RealmBlock { realm -> String in
                                            guard let speechMod = realm.resolve(speechMod) else { return "square" }
                                            let speechModNovelIDSet = Set(speechMod.targetNovelIDArray)
                                            let targetNovelIDSet = Set(novelIDArray)
                                            if targetNovelIDSet.isSubset(of: speechModNovelIDSet) {
                                                return "checkmark.square"
                                            }else if targetNovelIDSet.intersection(speechModNovelIDSet).isEmpty {
                                                return "square"
                                            }else {
                                                return "minus.square"
                                            }
                                        }
                                    }
                                    func addSpeechModButton(buttonSection:Section, speechMod:ThreadSafeReference<RealmSpeechModSetting>, title: String) {
                                        
                                        buttonSection <<< ButtonRow() {
                                            $0.title = title
                                            $0.cell.textLabel?.numberOfLines = 0
                                            $0.cell.accessibilityTraits = .button
                                        }.onCellSelection({ cell, row in
                                            switch getSpeechModCheckSystemIconName(speechMod: speechMod, novelIDArray: checkedNovelIDArray) {
                                            case "checkmark.square":
                                                // TODO: このあたりから再開する
                                                break
                                            case "square":
                                                break
                                            case "minus.square":
                                                fallthrough
                                            default:
                                                break
                                            }
                                        })
                                    }
                                    let buttonSection = Section()
                                    RealmUtil.RealmBlock { realm in
                                        let targetSpeechModArray = RealmSpeechModSetting.SearchSettingsForContainsAnyNovelID(realm: realm, novelIDArray: checkedNovelIDArray)
                                        
                                    }
                                    epvc.form +++ buttonSection
                                    let closeSection = Section ()
                                    closeSection <<< ButtonRow() {
                                        $0.title = NSLocalizedString("Close_button", comment: "Close")
                                        $0.cell.textLabel?.numberOfLines = 0
                                        $0.cell.accessibilityTraits = .button
                                    }.onCellSelection({ cell, row in
                                        epvc.close(animated: true, completion: nil)
                                    })
                                    epvc.form +++ closeSection
                                    let novelSection = Section(NSLocalizedString("BookShelfTreeViewController_checkboxselected_targetTitles_section", comment: "対象の小説"))
                                    for novelID in checkedNovelIDArray {
                                        let novelTitle = novelIDTitleMap[novelID]
                                        novelSection <<< LabelRow() {
                                            $0.title = "\(novelTitle ?? "-")"
                                            $0.cell.textLabel?.numberOfLines = 0
                                            $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                                        }
                                    }
                                    epvc.form +++ novelSection

                                }, parentViewController: self, animated: true, completion: nil)
                            })
                        })
                    }
                    func AddDeleteNovelButton(buttonSection: Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_DeleteNovel",
                                comment: "小説を削除する"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false, completion: {
                                DispatchQueue.main.async {
                                    NiftyUtility.EasyDialogTwoButton(viewController: self, title: nil, message: String(format: NSLocalizedString("BookShelfTreeViewController_checkboxselected_confirm_delete", comment: "本当に%d件の小説を削除して良いですか？"), checkedNovelIDArray.count), button1Title: NSLocalizedString("Cancel_button", comment: "Cancel"), button1Action: nil, button2Title: NSLocalizedString("OK_button", comment: "OK")) {
                                        NiftyUtility.EasyDialogNoButton(viewController: self, title: nil, message: String(format: NSLocalizedString("BookShelfTreeViewController_checkboxselected_confirm_delete_working", comment: "%d個の小説を削除中"), checkedNovelIDArray.count)) { dialog in
                                            DispatchQueue.global(qos: .userInitiated).async {
                                                RealmUtil.Write { realm in
                                                    for novelID in novelIDTitleMap.keys {
                                                        if let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) {
                                                            novel.delete(realm: realm)
                                                        }
                                                    }
                                                }
                                                DispatchQueue.main.async {
                                                    dialog.dismiss(animated: false) {
                                                        NiftyUtility.EasyDialogMessageDialog(
                                                            viewController: self,
                                                            message: String(format: NSLocalizedString(
                                                                "BookShelfTreeViewController_checkboxselected_confirm_delete_done_mesage",
                                                                comment: "%d件の小説を削除しました"
                                                            ), checkedNovelIDArray.count)
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            })
                        })
                    }
                    func AddCreateBackupFileButton(buttonSection: Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_CreateBackupFile",
                                comment: "バックアップファイルの生成"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: false, completion: {
                                NovelSpeakerUtility.CreateNovelOnlyBackup(novelIDArray: checkedNovelIDArray, viewController: self) { (fileUrl, fileName) in
                                    DispatchQueue.main.async {
                                        let activityViewController = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
                                        let frame = self.view.bounds
                                        activityViewController.popoverPresentationController?.sourceView = self.view
                                        activityViewController.popoverPresentationController?.sourceRect = CGRect(x: frame.width / 2 - 60, y: frame.size.height - 50, width: 120, height: 50)
                                        self.present(activityViewController, animated: true, completion: nil)
                                    }
                                }
                            })
                        })
                    }
                    func AddSendToAppleWatchButton(buttonSection:Section, epvc:EurekaPopupViewController) {
                        buttonSection <<< ButtonRow() {
                            $0.title = NSLocalizedString(
                                "BookShelfTreeViewController_checkboxselected_SendToAppleWatch",
                                comment: "Apple Watchへ転送"
                            )
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: true) {
                                if WatchSessionCoordinator.isWatchTransferReady {
                                    WatchSessionCoordinator.shared.TransferNovels(novelIDArray: checkedNovelIDArray)
                                    let format = NSLocalizedString("BookShelfTreeViewController_checkboxselected_SendToAppleWatch_QueuedFormat", comment: "%d冊の小説をApple Watchへの転送キューに追加しました。Watch側への反映には少し時間がかかることがあります。")
                                    NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: String(format: format, checkedNovelIDArray.count), buttonTitle: nil, buttonAction: nil)
                                } else {
                                    NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("BookShelfTreeViewController_checkboxselected_SendToAppleWatch_Failed", comment: "Apple Watchへ転送できませんでした。Apple Watch側のことせかいを一度起動してから、もう一度お試しください。"), buttonTitle: nil, buttonAction: nil)
                                }
                            }
                        })
                    }
                    func AddCancelButton(cancelSection: Section, epvc:EurekaPopupViewController) {
                        cancelSection <<< ButtonRow() {
                            $0.title = NSLocalizedString("Cancel_button", comment: "Cancel")
                            $0.cell.textLabel?.numberOfLines = 0
                            $0.cell.accessibilityTraits = .button
                        }.onCellSelection({ cell, row in
                            epvc.close(animated: true, completion: nil)
                        })
                    }
                    EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: {
                        epvc in
                        let buttonSection = Section(NSLocalizedString("BookShelfTreeViewController_toggleCheckBoxesButtonTapped_firstMenu_title", comment: "選択された小説への操作"))
                        AddNovelUpdateCheckButton(buttonSection: buttonSection, epvc: epvc)
                        AddStopUpdateCheckButton(buttonSection: buttonSection, epvc: epvc)
                        AddEnableUpdateCheckButton(buttonSection: buttonSection, epvc: epvc)
                        AddEnableLikeCheckButton(buttonSection: buttonSection, epvc: epvc)
                        AddDisableLikeCheckButton(buttonSection: buttonSection, epvc: epvc)
                        AddAssignFolderButton(buttonSection: buttonSection, epvc: epvc)
                        AddDeleteNovelButton(buttonSection: buttonSection, epvc: epvc)
                        AddCreateBackupFileButton(buttonSection: buttonSection, epvc: epvc)
                        if WatchSessionCoordinator.isWatchPaired {
                            AddSendToAppleWatchButton(buttonSection: buttonSection, epvc: epvc)
                        }
                        epvc.form +++ buttonSection
                        let cancelSection = Section()
                        AddCancelButton(cancelSection: cancelSection, epvc: epvc)
                        epvc.form +++ cancelSection
                        let novelSection = Section(NSLocalizedString("BookShelfTreeViewController_checkboxselected_targetTitles_section", comment: "対象の小説") + "(\(checkedNovelIDArray.count))")
                        for novelID in checkedNovelIDArray {
                            let novelTitle = novelIDTitleMap[novelID]
                            novelSection <<< LabelRow() {
                                $0.title = novelTitle ?? "-"
                                $0.cell.textLabel?.numberOfLines = 0
                                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
                            }
                        }
                        epvc.form +++ novelSection
                    },
                    parentViewController: self,
                    animated: true,
                    completion: nil)
                }
            }
        }
    }
    
    @objc func toggleCheckboxesButtonTapped() {
        if NovelSpeakerUtility.IsNotDisplayNovelMultiSelectCheckbox() == false && self.showCheckboxes == false {
            NiftyUtility.EasyDialogOneButtonWithSwitch(viewController: self, title: nil, message: NSLocalizedString("BookShelfTreeViewController_toggleCheckboxesButtonTapped_InformationMessage", comment: "小説の複数選択モードに入りました。\nこのモードを抜けるには先ほど押したボタンをもう一度押す必要があります。"), switchMessage: NSLocalizedString("BookShelfTreeViewController_toggleCheckboxesButtonTapped_Information_IsNotDisplayInformationSwitch", comment: "このメッセージを二度と出さない"), button1Title: nil) { isNotDisplay in
                NovelSpeakerUtility.SetIsNotDisplayNovelMultiSelectCheckbox(IsDisplay: isNotDisplay)
            }
            toggleCheckboxes()
            return
        }
        if self.showCheckboxes == true {
            self.actionMultiSelectedNovels()
        }
        toggleCheckboxes()
    }
    private func updateToggleStateForVisibleCells() {
        guard let indexPathsForVisibleRows = tableView.indexPathsForVisibleRows else { return }
        
        for indexPath in indexPathsForVisibleRows {
            if let cell = tableView.cellForRow(at: indexPath) as? BookShelfTreeViewCell, let (node, _) = getNode(indexPath: indexPath) {
                if self.showCheckboxes {
                    cell.displayCheckBoxButton()
                    cell.updateCheckboxImage(for: node.selectionState, showCheckbox: self.showCheckboxes)
                }else{
                    cell.hideCheckBoxButton()
                }
            }
        }
    }

    func updateParentSelectionStates(for node: BookShelfRATreeViewCellData) {
        var currentNode = node.parentNode
        while let parent = currentNode {
            parent.updateSelectionState()
            currentNode = parent.parentNode
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let (node, _) = getNode(indexPath: indexPath) else { return }
        if node.childrens != nil {
            toggleFolderExpandState(node: node)
            if self.isFolderExpanded() {
                self.setExpandIcon()
            }else{
                self.setCollapseIcon()
            }
            return
        }
        // フォルダの開閉以外であれば、チェックボックスの選択をしたことにする
        if self.showCheckboxes {
            self.checkboxTapped(for: indexPath)
            return
        }
        if let novelID = node.novelID {
            // currentReadingNovelID の小説を開いた(最後に開いていた小説を開いた)なら、
            // updateReadDate は呼ばないで良いという事にします。
            let currentReadingNovelID:String = RealmUtil.RealmBlock { (realm) -> String in
                guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return "" }
                return globalState.currentReadingNovelID
            }
            pushNextView(novelID: novelID, isNeedSpeech: false, isNeedUpdateReadDate: currentReadingNovelID != novelID)
        }
    }
    
    override func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if let floatingButton = self.resumeSpeechFloatingButton {
            let isEnd = floatingButton.scrollViewDidScroll(scrollView)
            if isEnd {
                self.resumeSpeechFloatingButton = nil
            }
        }
    }
    
    #if !targetEnvironment(macCatalyst)
    @objc func refreshControlValueChangedEvent(sendor:UIRefreshControl) {
        sendor.endRefreshing()
        refreshButtonClicked(sender: self)
    }
    #endif

    // 検索条件やソート条件を考慮した上での NarouContent の Array を返します
    func getNovelArray(realm: Realm, sortType:NarouContentSortType) -> [RealmNovel]? {
        guard var allNovels = RealmNovel.GetAllObjectsWith(realm: realm) else { return nil }
        if let searchText = self.searchText, searchText.count > 0 {
            allNovels = allNovels.filter("title CONTAINS %@ OR writer CONTAINS %@", searchText, searchText)
        }
        let novelArray:[RealmNovel]
        switch sortType {
        case .Ncode:
            novelArray = Array(allNovels.sorted(byKeyPath: "novelID", ascending: true))
        case .NovelUpdatedAtWithFolder:
            fallthrough
        case .NovelUpdatedAt:
            novelArray = Array(allNovels.sorted(byKeyPath: "lastDownloadDate", ascending: false))
        case .LastReadDateWithFolder:
            fallthrough
        case .AppleWatchTransferState:
            fallthrough
        case .LastReadDate:
            novelArray = Array(allNovels.sorted(byKeyPath: "lastReadDate", ascending: false))
        case .Writer:
            novelArray = Array(allNovels.sorted(byKeyPath: "writer", ascending: false))
        case .LikeLevel:
            // calcLikeLevel() は novelLikeOrder(List)の線形探索なので、比較のたびに呼ぶと
            // 実質 O(n^2 log n) になり数千冊で顕著に遅くなる。
            // novelID→お気に入り度 の辞書を一度だけ作ってから比較する。
            var likeLevelMap:[String:Int] = [:]
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                let likeCount = globalState.novelLikeOrder.count
                for (index, novelID) in globalState.novelLikeOrder.enumerated() {
                    likeLevelMap[novelID] = likeCount - index
                }
            }
            novelArray = allNovels.sorted { (a, b) -> Bool in
                return likeLevelMap[a.novelID] ?? 0 > likeLevelMap[b.novelID] ?? 0
            }
        case .WebSite:
            // .WebSite はどうせ host を key とした辞書に入れてからsortするのでここでsortして返す意味がありません。
            novelArray = Array(allNovels)
        case .CreatedDate:
            novelArray = Array(allNovels.sorted(byKeyPath: "createdDate", ascending: false))
        case .PageCount:
            novelArray = allNovels.sorted(by: { (a, b) -> Bool in
                let aId = RealmStoryBulk.StoryIDToChapterNumber(storyID: a.m_lastChapterStoryID)
                let bId = RealmStoryBulk.StoryIDToChapterNumber(storyID: b.m_lastChapterStoryID)
                return aId < bId
            })
        case .UnreadChapterCount:
            // ソート(未読章数順)は createUnreadChapterCountBookShelfRATreeViewCellDataTree() 側で
            // 未読章数の計算と同時に行う
            novelArray = Array(allNovels)
        case .Title:
            fallthrough
        case .SelfCreatedFolder:
            fallthrough
        case .KeywordTag:
            fallthrough
        @unknown default:
            novelArray = Array(allNovels.sorted(byKeyPath: "title", ascending: false))
        }
        if bookShelfFilterCondition.isActive {
            return applyBookShelfFilter(realm: realm, novels: novelArray)
        }
        return novelArray
    }

    /// 検索の「絞り込み」条件。検索文字列(searchText)と同じく永続化しない(アプリ再起動で解除)
    struct BookShelfFilterCondition {
        enum UnreadState { case none, hasUnread, caughtUp }
        enum WatchState { case none, transferred, notTransferred }
        var unread:UnreadState = .none
        var likedOnly:Bool = false
        var watch:WatchState = .none
        var isActive:Bool { return unread != .none || likedOnly || watch != .none }
    }
    var bookShelfFilterCondition = BookShelfFilterCondition()

    /// 未読章数。RealmNovel の保存済みフィールドの参照だけなので全件ループしても安価。
    /// 「読了(未読 0)」の判定は本棚の栞ゲージが紫になる条件
    /// (BookShelfTreeViewCell.applyCurrentReadingPointToIndicatorWith: 最終章 かつ
    /// 章の最後まで(±10文字の誤差許容)読んだ)と同じにしてある。
    /// 最終章を開いているだけでまだ読み終えていないものは「あと1章分残っている」として 1 を返す
    /// (青空文庫のような1ページ構成の長い小説を途中まで読んだ場合の対策)。
    static func unreadChapterCount(novel:RealmNovel) -> Int {
        let lastChapter = novel.lastChapterNumber ?? 0
        guard let readingChapter = novel.readingChapterNumber else {
            // 一度も開いていない = 全部未読として扱う
            return max(0, lastChapter)
        }
        if readingChapter == lastChapter {
            let readLocation = novel.m_readingChapterReadingPoint
            let contentCount = novel.m_readingChapterContentCount > 0 ? novel.m_readingChapterContentCount : 1
            if contentCount <= readLocation + 10 {
                return 0  // 読了
            }
            return 1  // 最終章の途中
        }
        if readingChapter > lastChapter {
            // 栞が最終章より先に進んでいる壊れ気味のデータ
            // (章構成の変更・再ダウンロード・バックアップ復元などで章数が減ると起きる)。
            // 栞ゲージの判定(reading == last の等値比較)では読了(紫)にならないので、
            // ここでも読了扱いにしない(見た目のゲージ色と判定を揃える)
            return 1
        }
        return lastChapter - readingChapter
    }

    func applyBookShelfFilter(realm: Realm, novels:[RealmNovel]) -> [RealmNovel] {
        let condition = bookShelfFilterCondition
        // Set を1回だけ構築して O(1) 判定にする(calcLikeLevel 等の線形探索は使わない)
        var likedSet:Set<String> = []
        if condition.likedOnly, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
            likedSet = Set(globalState.novelLikeOrder.map { $0 })
        }
        let watchSet:Set<String>
        if condition.watch != .none {
            watchSet = WatchSessionCoordinator.WatchStoredNovelIDs()
        } else {
            watchSet = []
        }
        return novels.filter { novel in
            switch condition.unread {
            case .none:
                break
            case .hasUnread:
                if BookShelfTreeViewController.unreadChapterCount(novel: novel) <= 0 { return false }
            case .caughtUp:
                if BookShelfTreeViewController.unreadChapterCount(novel: novel) > 0 { return false }
            }
            if condition.likedOnly && !likedSet.contains(novel.novelID) { return false }
            switch condition.watch {
            case .none:
                break
            case .transferred:
                if !watchSet.contains(novel.novelID) { return false }
            case .notTransferred:
                if watchSet.contains(novel.novelID) { return false }
            }
            return true
        }
    }

    /// 絞り込み結果の件数だけを数える(ツリーは構築しない軽量パス。件数プレビュー用)
    func countNovelsForFilterPreview(condition:BookShelfFilterCondition) -> Int {
        return RealmUtil.RealmBlock { (realm) -> Int in
            guard var allNovels = RealmNovel.GetAllObjectsWith(realm: realm) else { return 0 }
            if let searchText = self.searchText, searchText.count > 0 {
                allNovels = allNovels.filter("title CONTAINS %@ OR writer CONTAINS %@", searchText, searchText)
            }
            let savedCondition = bookShelfFilterCondition
            bookShelfFilterCondition = condition
            defer { bookShelfFilterCondition = savedCondition }
            if !condition.isActive { return allNovels.count }
            return applyBookShelfFilter(realm: realm, novels: Array(allNovels)).count
        }
    }
    
    // 単純な本棚データの作成
    func createSimpleBookShelfRATreeViewCellDataTree(sortType:NarouContentSortType) -> (Bool,[BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: sortType) else { return (false,[]) }
            var result:[BookShelfRATreeViewCellData] = []
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }
    
    // 日付でフォルダ分けする共通処理。novelsDescending には対象日付の降順で渡すこと。
    // ソートは呼び出し側の1回だけで、ここでは単一パスで振り分ける
    // (旧実装はバケツごとに novels.sorted を再実行していて、数千冊で顕著に遅かった)。
    // フォルダ内の並びは旧実装と同じ日付昇順を踏襲する。
    func createDateBucketBookShelfRATreeViewCellDataTree(novelsDescending:[RealmNovel], dateOf:(RealmNovel)->Date) -> (Bool, [BookShelfRATreeViewCellData]) {
        struct filterStruct {
            let title:String
            let date:Date
        }
        let filterList = [
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_UpTo1DayAgo", comment: "1日前まで"), date: Date(timeIntervalSinceNow: -60*60*24)),
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_UpTo7DayAgo", comment: "7日前まで"), date: Date(timeIntervalSinceNow: -60*60*24*7)),
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_UpTo30DayAgo", comment: "30日前まで"), date: Date(timeIntervalSinceNow: -60*60*24*30)),
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_UpTo6MonthsAgo", comment: "6ヶ月前まで"), date: Date(timeIntervalSinceNow: -60*60*24*30*6)),
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_UpTo1YearAgo", comment: "1年前まで"), date: Date(timeIntervalSinceNow: -60*60*24*365)),
            filterStruct(title: NSLocalizedString("BookShelfRATreeViewController_BeforeThat", comment: "それ以前"), date: Date(timeIntervalSinceNow: -60*60*24*365*100)),
        ]
        let folders = filterList.map { (filter) -> BookShelfRATreeViewCellData in
            let folder = BookShelfRATreeViewCellData()
            folder.title = filter.title
            folder.childrens = []
            return folder
        }
        // 新しい順に走査して、新しいバケツから古いバケツへ単調に移動しながら詰める。
        // (以前は古い順に走査していたため、フォルダの中が古い順=最新が一番下になっていた)
        var folderIndex = 0
        for novel in novelsDescending {
            let date = dateOf(novel)
            while folderIndex < filterList.count - 1 && date <= filterList[folderIndex].date {
                folderIndex += 1
            }
            let data = BookShelfRATreeViewCellData()
            data.novelID = novel.novelID
            data.title = novel.title
            folders[folderIndex].addChild(data)
        }
        return (true, folders)
    }

    // 更新日時でフォルダ分けします(フォルダ分けする版)
    func createUpdateDateBookShelfRATreeViewCellDataTreeWithFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.NovelUpdatedAt) else { return (false,[]) }
            return createDateBucketBookShelfRATreeViewCellDataTree(novelsDescending: novels, dateOf: { $0.lastDownloadDate })
        }
    }

    // 小説を開いた日時でフォルダ分けします
    func createLastReadDateBookShelfRATreeViewCellDataTreeWithFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.LastReadDate) else { return (false,[]) }
            return createDateBucketBookShelfRATreeViewCellDataTree(novelsDescending: novels, dateOf: { $0.lastReadDate })
        }
    }

    // 未読章数でフォルダ分けします
    func createUnreadChapterCountBookShelfRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.UnreadChapterCount) else { return (false,[]) }
            // 未読章数の計算は m_*StoryID 文字列のパースだけなので全件でも安価。
            // 1回計算して (novel, 未読数) の配列を作り、未読数の降順に1回だけソートする
            let novelAndUnreadArray = novels.map { ($0, BookShelfTreeViewController.unreadChapterCount(novel: $0)) }
                .sorted { $0.1 > $1.1 }
            struct bucketStruct {
                let title:String
                let lowerBound:Int
            }
            let bucketList = [
                bucketStruct(title: NSLocalizedString("BookShelfRATreeViewController_UnreadBucket_100Plus", comment: "未読 100章以上"), lowerBound: 100),
                bucketStruct(title: NSLocalizedString("BookShelfRATreeViewController_UnreadBucket_10To99", comment: "未読 10〜99章"), lowerBound: 10),
                bucketStruct(title: NSLocalizedString("BookShelfRATreeViewController_UnreadBucket_1To9", comment: "未読 1〜9章"), lowerBound: 1),
                bucketStruct(title: NSLocalizedString("BookShelfRATreeViewController_UnreadBucket_CaughtUp", comment: "追いついている"), lowerBound: 0),
            ]
            let folders = bucketList.map { (bucket) -> BookShelfRATreeViewCellData in
                let folder = BookShelfRATreeViewCellData()
                folder.title = bucket.title
                folder.childrens = []
                return folder
            }
            var bucketIndex = 0
            for (novel, unreadCount) in novelAndUnreadArray {
                while bucketIndex < bucketList.count - 1 && unreadCount < bucketList[bucketIndex].lowerBound {
                    bucketIndex += 1
                }
                let data = BookShelfRATreeViewCellData()
                data.novelID = novel.novelID
                data.title = novel.title
                folders[bucketIndex].addChild(data)
            }
            return (true, folders)
        }
    }

    // Apple Watch への転送状況でフォルダ分けします
    func createAppleWatchTransferStateBookShelfRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.AppleWatchTransferState) else { return (false,[]) }
            let transferredNovelIDSet = WatchSessionCoordinator.WatchStoredNovelIDs()
            let transferredFolder = BookShelfRATreeViewCellData()
            transferredFolder.title = NSLocalizedString("BookShelfRATreeViewController_WatchBucket_Transferred", comment: "Apple Watchに転送済み")
            transferredFolder.childrens = []
            let notTransferredFolder = BookShelfRATreeViewCellData()
            notTransferredFolder.title = NSLocalizedString("BookShelfRATreeViewController_WatchBucket_NotTransferred", comment: "未転送")
            notTransferredFolder.childrens = []
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.novelID = novel.novelID
                data.title = novel.title
                if transferredNovelIDSet.contains(novel.novelID) {
                    transferredFolder.addChild(data)
                } else {
                    notTransferredFolder.addChild(data)
                }
            }
            return (true, [transferredFolder, notTransferredFolder])
        }
    }

    // 更新日時でフォルダ分けします(フォルダ分けしない版)
    func createUpdateDateBookShelfRATreeViewCellDataTreeWithoutFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.NovelUpdatedAt) else { return (false,[]) }
            var result = [] as [BookShelfRATreeViewCellData]
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }

    // 作者名でフォルダ分けします
    func createWriterBookShelfRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.Title) else { return (false,[]) }
            var dic = [String:Any]()
            for novel in novels {
                if var array = dic[novel.writer] as? [RealmNovel]{
                    array.append(novel)
                    dic[novel.writer] = array
                }else{
                    var array = [RealmNovel]()
                    array.append(novel)
                    dic[novel.writer] = array
                }
            }
            var targets = [String]()
            for key in dic.keys {
                targets.append(key)
            }
            targets.sort(){ $0 < $1 }
            
            var result = [BookShelfRATreeViewCellData]()
            for target in targets {
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                folder.title = target == "" ? NSLocalizedString("BookShelfRATreeViewController_UnknownWriter", comment: "(作者名不明)") : target
                if let novels = dic[target] as? [RealmNovel] {
                    for novel in novels.sorted(by: {$0.title < $1.title}) {
                        let data = BookShelfRATreeViewCellData()
                        data.novelID = novel.novelID
                        data.title = novel.title
                        folder.addChild(data)
                    }
                }
                result.append(folder)
            }
            return (true, result)
        }
    }
    
    // 自作のフォルダでフォルダ分けします
    func createBookShelfTagFolderRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.Title), let tags = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Folder) else { return (false,[]) }
            var result = [BookShelfRATreeViewCellData]()
            var listedNovelIDSet = Set<String>()
            var novelID2NovelMap = [String:RealmNovel]()
            for novel in novels {
                novelID2NovelMap[novel.novelID] = novel
            }
            for tag in tags {
                guard let novels = tag.targetNovelArrayFrom(novelID2NovelMap: novelID2NovelMap) else { continue }
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                folder.title = tag.name
                for novel in novels {
                    let data = BookShelfRATreeViewCellData()
                    data.novelID = novel.novelID
                    data.title = novel.title
                    folder.addChild(data)
                    listedNovelIDSet.insert(novel.novelID)
                }
                result.append(folder)
            }
            result.sort(by: { (a, b) -> Bool in
                a.title! < b.title!
            })
            var noListedNovels = [RealmNovel]()
            for novel in novels {
                if listedNovelIDSet.contains(novel.novelID) { continue }
                noListedNovels.append(novel)
            }
            if noListedNovels.count > 0 {
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                for novel in noListedNovels {
                    let data = BookShelfRATreeViewCellData()
                    data.novelID = novel.novelID
                    data.title = novel.title
                    folder.addChild(data)
                }
                folder.title = NSLocalizedString("BookShelfRATreeViewController_BookshelfNoListed", comment: "(未分類)")
                result.append(folder)
            }
            return (true, result)
        }
    }
    
    // キーワード(Tag)でフォルダ分けします
    func createBookShelfKeywordTagRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            // ２つ以上の小説が登録されていないタグは無視します。
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.Title), let tags = RealmNovelTag.GetObjectsFor(realm: realm, type: RealmNovelTag.TagType.Keyword)?.filter({ (tag) -> Bool in
                return tag.targetNovelIDArray.count >= 2
            }) else { return (false,[]) }
            var result = [BookShelfRATreeViewCellData]()
            var listedNovelIDSet = Set<String>()
            var novelIDToNovelMap:[String:RealmNovel] = [:]
            for novel in novels {
                novelIDToNovelMap[novel.novelID] = novel
            }
            for tag in tags {
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                folder.title = tag.name
                for novelID in tag.targetNovelIDArray {
                    if let novel = novelIDToNovelMap[novelID] {
                        let data = BookShelfRATreeViewCellData()
                        data.novelID = novel.novelID
                        data.title = novel.title
                        folder.addChild(data)
                        listedNovelIDSet.insert(novel.novelID)
                    }
                }
                result.append(folder)
            }
            result.sort(by: { (a, b) -> Bool in
                a.title! < b.title!
            })
            var noListedNovels = [RealmNovel]()
            for novel in novels {
                if listedNovelIDSet.contains(novel.novelID) { continue }
                noListedNovels.append(novel)
            }
            if noListedNovels.count > 0 {
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                for novel in noListedNovels {
                    let data = BookShelfRATreeViewCellData()
                    data.novelID = novel.novelID
                    folder.addChild(data)
                }
                folder.title = NSLocalizedString("BookShelfRATreeViewController_BookshelfNoListed", comment: "(未分類)")
                result.append(folder)
            }
            return (true, result)
        }
    }

    // 小説を開いた日時でフォルダ分けします(フォルダ分けしない版)
    func createLastReadDateBookShelfRATreeViewCellDataTreeWithoutFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.LastReadDate) else { return (false,[]) }
            var result = [] as [BookShelfRATreeViewCellData]
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }

    // 小説のお気に入りレベルで並べ替えます
    func createLikeLevelBookShelfRATreeViewCellDataTreeWithoutFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.LikeLevel) else { return (false,[]) }
            var result = [] as [BookShelfRATreeViewCellData]
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }
    
    func HostStringToLocalizedString(host:String) -> String {
        let convertTable:[String:String] = [
            "novelspeaker.example.com": NSLocalizedString("BookShelfRATreeViewController_HostNameTable_novelspeaker.example.com", comment: "自作小説"),
        ]
        guard let name = convertTable[host] else { return host }
        return name
    }
    
    // Webサイト(host)で並べ替えます
    func createWebSiteBookShelfRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool,[BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.WebSite) else { return (false, []) }
            var hostToNovelMap:[String:[RealmNovel]] = [:]
            let noListedString = NSLocalizedString("BookShelfRATreeViewController_BookshelfNoListed", comment: "(未分類)")
            for novel in novels {
                let host = URL(string: novel.novelID)?.host ?? noListedString
                if hostToNovelMap[host] == nil {
                    hostToNovelMap[host] = [RealmNovel]()
                }
                hostToNovelMap[host]?.append(novel)
            }
            var result = [BookShelfRATreeViewCellData]()
            for host in hostToNovelMap.keys {
                let folder = BookShelfRATreeViewCellData()
                folder.childrens = [BookShelfRATreeViewCellData]()
                folder.title = HostStringToLocalizedString(host: host)
                guard let novelSorted = hostToNovelMap[host]?.sorted(by: {$0.title < $1.title}) else { continue }
                for novel in novelSorted {
                    let data = BookShelfRATreeViewCellData()
                    data.novelID = novel.novelID
                    data.title = novel.title
                    folder.addChild(data)
                }
                result.append(folder)
            }
            result.sort(by: { (a, b) -> Bool in
                a.title! < b.title!
            })
            return (true, result)
        }
    }
    
    // 本棚に登録された順でフォルダ分けします(フォルダ分けしない版)
    func createCreatedDateBookShelfRATreeViewCellDataTreeWithoutFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.CreatedDate) else { return (false,[]) }
            var result = [] as [BookShelfRATreeViewCellData]
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }

    // 小説のページ数で並べ替えます
    func createPageCountBookShelfRATreeViewCellDataTreeWithoutFolder() -> (Bool, [BookShelfRATreeViewCellData]) {
        return RealmUtil.RealmBlock { (realm) -> (Bool, [BookShelfRATreeViewCellData]) in
            guard let novels = getNovelArray(realm: realm, sortType: NarouContentSortType.LikeLevel)?.sorted(by: {
                $0.lastChapterNumber ?? 0 > $1.lastChapterNumber ?? 0
            }) else { return (false,[]) }
            var result = [] as [BookShelfRATreeViewCellData]
            for novel in novels {
                let data = BookShelfRATreeViewCellData()
                data.childrens = nil
                data.novelID = novel.novelID
                data.title = novel.title
                result.append(data)
            }
            return (false, result)
        }
    }

    func getBookShelfRATreeViewCellDataTree() -> (Bool, [BookShelfRATreeViewCellData]) {
        var sortType:NarouContentSortType = .Title
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            sortType = globalState.bookShelfSortType
        }
        switch sortType {
        case .Ncode: fallthrough
        case .Title:
            return createSimpleBookShelfRATreeViewCellDataTree(sortType: sortType)
        case .NovelUpdatedAtWithFolder:
            return createUpdateDateBookShelfRATreeViewCellDataTreeWithFolder()
        case .NovelUpdatedAt:
            return createUpdateDateBookShelfRATreeViewCellDataTreeWithoutFolder()
        case .LastReadDate:
            return createLastReadDateBookShelfRATreeViewCellDataTreeWithoutFolder()
        case .Writer:
            return createWriterBookShelfRATreeViewCellDataTree()
        case .SelfCreatedFolder:
            return createBookShelfTagFolderRATreeViewCellDataTree()
        case .KeywordTag:
            return createBookShelfKeywordTagRATreeViewCellDataTree()
        case .LikeLevel:
            return createLikeLevelBookShelfRATreeViewCellDataTreeWithoutFolder()
        case .WebSite:
            return createWebSiteBookShelfRATreeViewCellDataTree()
        case .CreatedDate:
            return createCreatedDateBookShelfRATreeViewCellDataTreeWithoutFolder()
        case .PageCount:
            return createPageCountBookShelfRATreeViewCellDataTreeWithoutFolder()
        case .LastReadDateWithFolder:
            return createLastReadDateBookShelfRATreeViewCellDataTreeWithFolder()
        case .UnreadChapterCount:
            return createUnreadChapterCountBookShelfRATreeViewCellDataTree()
        case .AppleWatchTransferState:
            return createAppleWatchTransferStateBookShelfRATreeViewCellDataTree()
        default:
            break
        }
        return createSimpleBookShelfRATreeViewCellDataTree(sortType: NarouContentSortType.Title)
    }
    
    // targetNode.isExpanded の状態を反映させます。
    // この時、すでに表示されている部分にだけ反映させるので tableView.reloadAll() とは違う動きをします。
    func applyFolderExpandStateTo(node:BookShelfRATreeViewCellData, completion:(()->Void)?) {
        guard let targetNodeIndexPath = getIndexPath(node: node) else { return }
        var indexPaths: [IndexPath] = []
        
        let startIndex = targetNodeIndexPath.row + 1
        let endIndex = startIndex + node.childNodeCount
        for index in startIndex..<endIndex {
            indexPaths.append(IndexPath(row: index, section: targetNodeIndexPath.section))
        }
        
        DispatchQueue.main.async {
            UIView.animate(withDuration: 0.0, animations: {
                self.tableView.beginUpdates()
                if node.isExpanded {
                    self.tableView.insertRows(at: indexPaths, with: .automatic)
                } else {
                    self.tableView.deleteRows(at: indexPaths, with: .automatic)
                }
                self.tableView.endUpdates()
                self.tableView.layoutIfNeeded()
                self.checkAndUpdateSwitchFolderButtonImage()
            }, completion: { finished in
                // if finished { // この finished が false で呼び出されるタイミングがあるぽいので finished は確認しないことにします
                    completion?()
                //}
            })
        }
    }
    func toggleFolderExpandState(node:BookShelfRATreeViewCellData, completion:(()->Void)? = nil) {
        node.isExpanded = !node.isExpanded
        applyFolderExpandStateTo(node: node, completion: completion)
    }
    func expandFolder(node:BookShelfRATreeViewCellData, completion:(()->Void)? = nil) {
        if node.isExpanded == true {
            completion?()
            return
        }
        toggleFolderExpandState(node: node, completion: completion)
    }
    func expandFolderByReload(node:BookShelfRATreeViewCellData, completion:(()->Void)? = nil) {
        if node.isExpanded == true {
            completion?()
            return
        }
        node.isExpanded = true
        DispatchQueue.main.async {
            self.tableView.reloadData()
            self.tableView.layoutIfNeeded()
            self.checkAndUpdateSwitchFolderButtonImage()
            completion?()
        }
    }
    func collapseFolder(node:BookShelfRATreeViewCellData, completion:(()->Void)? = nil) {
        if node.isExpanded == false {
            completion?()
            return
        }
        toggleFolderExpandState(node: node, completion: completion)
    }

    func addPreviousNovelSpeakButtonIfNeeded(){
        RealmUtil.RealmBlock { (realm) -> Void in
            if RealmGlobalState.GetInstanceWith(realm: realm)?.isOpenRecentNovelInStartTime ?? true {
                return
            }

            guard let lastReadStory = RealmGlobalState.GetLastReadStory(realm: realm), let lastReadNovel = RealmNovel.SearchNovelWith(realm: realm, novelID: lastReadStory.novelID) else {
                return
            }
            if let storyCount = lastReadNovel.lastChapterNumber, lastReadStory.chapterNumber >= storyCount && (lastReadStory.readLocation(realm: realm) + 5) >= lastReadStory.content.lengthOfBytes(using: .utf8) {
                return
            }
            let lastReadNovelID = lastReadNovel.novelID
            let lastReadNovelTitle = lastReadNovel.title

            DispatchQueue.main.async {
                if let oldFloatingButton = self.resumeSpeechFloatingButton {
                    oldFloatingButton.hide()
                    self.resumeSpeechFloatingButton = nil
                }
                self.resumeSpeechFloatingButton = FloatingButton.createNewFloatingButton()
                guard let floatingButton = self.resumeSpeechFloatingButton else {
                    return
                }
                floatingButton.assignToView(view: self.tableView, currentOffset: self.tableView.contentOffset, text: String(format: NSLocalizedString("BookShelfTableViewController_Resume:", comment: "再生:%@"), lastReadNovelTitle), animated: true) {
                    floatingButton.hideAnimate()
                    self.resumeSpeechFloatingButton = nil
                    if ActivityIndicatorManager.isEnable(id: NovelSpeakerUtility.GetLongLivedOperationIDWatcherID()) {
                        DispatchQueue.main.async {
                            let lock = NSLock()
                            var isDismiss:Bool = false
                            let dialog = NiftyUtility.EasyDialogBuilder(self)
                                .text(content: NSLocalizedString("BookShelfRATreeViewController_WaitingiCloudSync_Message", comment: "iCloud上のデータ同期を待っています。\n同期が完了した場合、自動で再生を開始します。(なお、完了判定は失敗する事があります)"))
                                .addButton(title: NSLocalizedString("BookShelfRATreeViewController_WaitingiCloudSync_DismissButton", comment: "同期を待たずに再生を開始する")) { (dialog) in
                                    lock.lock()
                                    defer { lock.unlock() }
                                    if isDismiss == true { return }
                                    isDismiss = true
                                    dialog.dismiss(animated: false) {
                                        self.pushNextView(novelID: lastReadNovelID, isNeedSpeech: true, isNeedUpdateReadDate: false)
                                    }
                                }.addButton(title: NSLocalizedString("BookShelfRATreeViewController_WaitingiCloudSync_CancelButton", comment: "再生をキャンセルする")) { (dialog) in
                                    lock.lock()
                                    defer { lock.unlock() }
                                    if isDismiss == true { return }
                                    isDismiss = true
                                    dialog.dismiss(animated: true, completion: nil)
                                }.build()
                            dialog.show()
                            func syncWatcher() {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                                    lock.lock()
                                    defer { lock.unlock() }
                                    guard let self = self, isDismiss == false else { return }
                                    if ActivityIndicatorManager.isEnable(id: NovelSpeakerUtility.GetLongLivedOperationIDWatcherID()) {
                                        syncWatcher()
                                        return
                                    }
                                    isDismiss = true
                                    dialog.dismiss(animated: false) {
                                        self.pushNextView(novelID: lastReadNovelID, isNeedSpeech: true, isNeedUpdateReadDate: false)
                                    }
                                }
                            }
                            syncWatcher()
                        }
                    }else{
                        self.pushNextView(novelID: lastReadNovelID, isNeedSpeech: true, isNeedUpdateReadDate: false)
                    }
                }
            }
        }
    }
    
    func HighlightNovel(novelID:String, doScroll:Bool, completion:(()->Void)? = nil) {
        DispatchQueue.global(qos: .userInitiated).async {
            for cellItem in self.displayDataArray {
                // tree が展開されるのは一段目までです(´・ω・`)
                if let childrens = cellItem.childrens {
                    for cellItemChild in childrens {
                        if cellItemChild.novelID == novelID {
                            self.expandFolderByReload(node: cellItem) {
                                if let indexPath = self.getIndexPath(node: cellItemChild) {
                                    DispatchQueue.main.async {
                                        UIView.animate(withDuration: 0.0) {
                                            let isVisible = self.tableView.indexPathsForVisibleRows?.contains(indexPath) ?? false
                                            self.tableView.selectRow(at: indexPath, animated: false, scrollPosition: !doScroll ? .none : isVisible ? .none : .middle)
                                        } completion: { finished in
                                            //if finished { // この finished が false で呼び出されるタイミングがあるぽいので finished は確認しないことにします
                                                completion?()
                                            //}
                                        }
                                    }
                                }else{
                                    completion?()
                                }
                            }
                            return
                        }
                    }
                }
                if cellItem.novelID == novelID, let indexPath = self.getIndexPath(node: cellItem)  {
                    DispatchQueue.main.async {
                        UIView.animate(withDuration: 0.0) {
                            let isVisible = self.tableView.indexPathsForVisibleRows?.contains(indexPath) ?? false
                            self.tableView.selectRow(at: indexPath, animated: false, scrollPosition: !doScroll ? .none : isVisible ? .none : .middle)
                        } completion: { finished in
                            //if finished { // この finished が false で呼び出されるタイミングがあるぽいので finished は確認しないことにします
                                completion?()
                            //}
                        }
                        self.checkAndUpdateSwitchFolderButtonImage()
                    }
                    return
                }
            }
            completion?()
        }
    }
    func HighlightCurrentReadingNovel(doScroll:Bool, completion:(()->Void)? = nil) {
        let novelID:String? = RealmUtil.RealmBlock { (realm) -> String? in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return nil }
            return globalState.currentReadingNovelID
        }
        guard let targetNovelID = novelID else {
            completion?()
            return
        }
        HighlightNovel(novelID: targetNovelID, doScroll: doScroll, completion: completion)
    }
    
    func setExpandIcon() {
        DispatchQueue.main.async {
            self.switchFolderButton.setImage(UIImage(systemName: "rectangle.compress.vertical"), for: .normal)
        }
    }
    func setCollapseIcon() {
        DispatchQueue.main.async {
            self.switchFolderButton.setImage(UIImage(systemName: "rectangle.expand.vertical"), for: .normal)
        }
    }
    
    func checkAndUpdateSwitchFolderButtonImage() {
        if isFolderExpanded() {
            setExpandIcon()
        }else{
            setCollapseIcon()
        }
    }
    
    func reloadAllData(doScroll: Bool, completion:(()->Void)? = nil) {
        let (hasFolder, displayDataArray) = getBookShelfRATreeViewCellDataTree()
        var selectedNovelCount = 0
        var afterArray = displayDataArray
        do {
            // before から after に selectionState をコピーします。
            func transferSelectionStates(before: [BookShelfRATreeViewCellData], after: inout [BookShelfRATreeViewCellData]) -> Int {
                // beforeのnovelIDをキー、selectionStateを値とするDictionaryを作成
                let selectionStateMap = Dictionary(uniqueKeysWithValues: before.filter({$0.novelID != nil}).map { ($0.novelID ?? "", $0.selectionState) })
                
                var selectedNovelCount = 0
                // afterの各要素に対して、対応するselectionStateを適用
                for i in 0..<after.count {
                    guard let novelID = after[i].novelID else { continue }
                    if let state = selectionStateMap[novelID] {
                        after[i].selectionState = state
                        if state == .fullySelected {
                            selectedNovelCount += 1
                        }
                    }
                }
                return selectedNovelCount
            }
            
            let beforeArray = self.displayDataArray
            afterArray = displayDataArray
            for n in 0..<beforeArray.count {
                if n >= afterArray.count { break }
                let before = beforeArray[n]
                let after = afterArray[n]
                if before.title == after.title, let beforeChildrens = before.childrens, var afterChildrens = after.childrens {
                    // 開いている状態をコピー
                    after.isExpanded = before.isExpanded
                    // チェック状態をコピー(フォルダの中の分)
                    if before.selectionState != .unselected {
                        selectedNovelCount += transferSelectionStates(before: beforeChildrens, after: &afterChildrens)
                    }
                }
            }
            // チェック状態をコピー(フォルダの外の分)
            selectedNovelCount += transferSelectionStates(before: beforeArray, after: &afterArray)
        }
        DispatchQueue.main.async {
            // 表示されているものを元にスクロール位置を合わせようと努力します
            var selectedNovelID:String? = nil
            if let selectedIndexPath = self.tableView.indexPathsForSelectedRows?.first, let (cellData, _) = self.getNode(indexPath: selectedIndexPath), let novelID = cellData.novelID {
                selectedNovelID = novelID
            }
            self.displayDataArray = afterArray
            self.updateMultiSelectViewSelectCount(selectCount: selectedNovelCount)
            UIView.animate(withDuration: 0.0) {
                self.tableView.reloadData()
                self.tableView.layoutIfNeeded()
            } completion: { finished in
                //if finished { // この finished が false で呼び出されるタイミングがあるぽいので finished は確認しないことにします
                    if hasFolder {
                        self.switchFolderButton.isEnabled = true
                    }else{
                        self.switchFolderButton.isEnabled = false
                    }
                    if let selectedNovelID = selectedNovelID {
                        self.HighlightNovel(novelID: selectedNovelID, doScroll: doScroll, completion: completion)
                    }else {
                        self.HighlightCurrentReadingNovel(doScroll: doScroll, completion: completion)
                    }
                //}
            }
        }
    }

    func reloadAllDataAndScrollToCurrentReadingContent(){
        DispatchQueue.global(qos: .userInitiated).async {
            self.reloadAllData(doScroll: true) {
                self.addPreviousNovelSpeakButtonIfNeeded()
            }
        }
    }
    
    func StopObservers() {
        novelArrayNotificationToken = nil
        globalStateNotificationToken = nil
        novelTagNotificationToken = nil
    }
    
    func RestartObservers() {
        StopObservers()
        registObserver()
    }

    func registNotificationCenter() {
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.RealmSettingChanged, queue: .main) { (notification) in
            DispatchQueue.main.async {
                self.reloadAllDataAndScrollToCurrentReadingContent()
                self.registObserver()
            }
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.BarButtonSpacingChanged, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperRightEdgeProbe.restartAfterExternalEvent()
            self.upperLeadingProbe.restartAfterExternalEvent()
            // 間隔が変わると使える幅も変わるので、作り直しフラグを立て、幅予算を更新する。
            self.invalidateUpperButtonLayout()
            self.assinButtons()
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.BookshelfRightTopButtonTitleChanged, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperRightEdgeProbe.restartAfterExternalEvent()
            self.upperLeadingProbe.restartAfterExternalEvent()
            // ボタンの表示/非表示が変わったので、幅予算とメニューを更新する。
            self.invalidateUpperButtonLayout()
            self.assinButtons()
        }
        // Dynamic Type の文字サイズ変更で使える幅が変わるので、幅予算を更新する。
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: UIContentSizeCategory.didChangeNotification, queue: .main) { [weak self] (notification) in
            guard let self = self else { return }
            self.upperRightEdgeProbe.restartAfterExternalEvent()
            self.upperLeadingProbe.restartAfterExternalEvent()
            self.invalidateUpperButtonLayout()
            self.assignRightBarButtons()
        }
    }

    func unregistNotificationCenter() {
        NovelSpeakerNotificationTool.removeObserver(selfObject: ObjectIdentifier(self))
    }
    
    func registNovelArrayObserver() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novelArray = RealmNovel.GetAllObjectsWith(realm: realm) else { return }
            novelArrayNotificationToken = novelArray.observe { (change) in
                switch change {
                case .initial(_):
                    break
                case .update(let objects, let deletions, let insertions, let modifications):
                    if deletions.count > 0 || insertions.count > 0 {
                        DispatchQueue.global(qos: .userInteractive).async {
                            self.reloadAllData(doScroll: false)
                        }
                        return
                    }
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard modifications.count > 0, let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                        let sortType = globalState.bookShelfSortType
                        if sortType == .LastReadDate {
                            let gapDate = Date(timeIntervalSinceNow: -5) // 5秒前までなら今書き変わったと思い込む
                            for index in modifications {
                                if objects.count > index {
                                    let obj = objects[index]
                                    if obj.lastReadDate > gapDate {
                                        if let novelID = self.displayDataArray.first?.novelID, novelID == obj.novelID {
                                            // 既に先頭がその小説なら表示しなおす必要は無い
                                            continue
                                        }
                                        DispatchQueue.global(qos: .userInteractive).async {
                                            self.reloadAllData(doScroll: false)
                                        }
                                        return
                                    }
                                }
                            }
                        }else if sortType == .NovelUpdatedAt || sortType == .NovelUpdatedAtWithFolder {
                            let gapDate = Date(timeIntervalSinceNow: -5) // 5秒前までなら今書き変わったと思い込む
                            for index in modifications {
                                if objects.count > index {
                                    let obj = objects[index]
                                    if obj.lastDownloadDate > gapDate {
                                        if let novelID = self.displayDataArray.first?.novelID, novelID == obj.novelID {
                                            // 既に先頭がその小説なら表示しなおす必要は無い
                                            continue
                                        }
                                        if let novelID = self.displayDataArray.first?.childrens?.first?.novelID, novelID == obj.novelID {
                                            // フォルダ分けされていたとしても、最初のフォルダの最初の要素であれば表示しなおす必要はない
                                            continue
                                        }
                                        DispatchQueue.global(qos: .userInteractive).async {
                                            self.reloadAllData(doScroll: false)
                                        }
                                        return
                                    }
                                }
                            }
                        }
                    }
                case .error(_):
                    break
                }
            }
        }
    }
    
    func registGlobalStateObserver() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
            self.globalStateNotificationToken = globalState.observe({ (change) in
                switch change {
                case .change(_, let propertyArray):
                    for property in propertyArray {
                        if property.name == "bookshelfViewButtonSettingArrayData" {
                            DispatchQueue.main.async {
                                self.upperRightEdgeProbe.restartAfterExternalEvent()
                                self.upperLeadingProbe.restartAfterExternalEvent()
                                self.invalidateUpperButtonLayout()
                                self.assinButtons()
                            }
                        }
                    }
                    break
                case .deleted:
                    break
                case .error(_):
                    break
                }
            })
        }
    }
    
    func registNovelTagObserver() {
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let tagArray = RealmNovelTag.GetAllObjectsWith(realm: realm) else { return }
            self.novelTagNotificationToken = tagArray.observe({ (change) in
                switch change {
                case .error(_):
                    break
                case .initial(_):
                    break
                case .update(let objects, deletions: _, insertions: _, modifications: _):
                    let sortType = RealmUtil.RealmBlock { (realm) -> NarouContentSortType in
                        guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return .Title }
                        return globalState.bookShelfSortType
                    }
                    switch sortType {
                    case .KeywordTag:
                        if objects.filter({$0.type == RealmNovelTag.TagType.Keyword}).count <= 0 {
                            return
                        }
                        break
                    case .SelfCreatedFolder:
                        if objects.filter({$0.type == RealmNovelTag.TagType.Folder}).count <= 0 {
                            return
                        }
                        break
                    default:
                        return
                    }
                    DispatchQueue.global(qos: .userInteractive).async {
                        self.reloadAllData(doScroll: false)
                    }
                }
            })
        }
    }
    
    func registObserver() {
        registNovelArrayObserver()
        registGlobalStateObserver()
        registNovelTagObserver()
    }
    
    // ボタン群の再利用用。配置結果を次回の幅計算には戻さない。
    weak var upperButtonContainerView: UIView?
    weak var upperButtonStackView: UIStackView?
    private var upperButtonWidthConstraint: NSLayoutConstraint?
    private var searchWidthConstraint: NSLayoutConstraint?
    private var leadingStack: UIStackView?
    private var leadingContainer: UIView?
    private var leadingWidthConstraint: NSLayoutConstraint?
    private let bookshelfTitleLabel = UILabel()
    private let suppressedTitleView = UIView(frame: .zero)
    private var isAssigningUpperButtons = false
    private let upperRightEdgeProbe = NovelSpeakerUtility.UpperButtonBarLayout.RightEdgeProbe()
    private let upperLeadingProbe = NovelSpeakerUtility.UpperButtonBarLayout.LeadingProbe()
    var currentUpperButtonBarLayoutSignature: String?

    func invalidateUpperButtonLayout() {
        self.isUpperRightButtonsChanged = true
    }

    /// 左右のボタン・中央タイトル/タブが使う領域を先に予約する。
    /// タブの推定値とUIKitの公開フレームは区別し、非接続のtabBarは座標変換しない。
    private func upperButtonBudget() -> (usable: CGRect, center: CGRect?, titleWidth: CGFloat, searchPreferred: CGFloat, searchMaximum: CGFloat, signature: String)? {
        guard let window = viewIfLoaded?.window,
              let bar = navigationController?.navigationBar,
              bar.window === window, bar.bounds.width > 1 else { return nil }
        let safe = bar.bounds.inset(by: bar.safeAreaInsets)
        // カスタム内容の外側にUIKitが置く余白も予約する（実測値ではなく方針値）。
        let edge: CGFloat = 24
        let measuredRight = upperRightEdgeProbe.resolve(controller: self) { [weak self] in self?.assignRightBarButtons() }
        guard measuredRight != nil || currentUpperButtonBarLayoutSignature == nil || upperRightEdgeProbe.usesBootstrap else {
            return nil
        }
        let leading = upperLeadingProbe.resolve(controller: self, stableRightEdge: measuredRight) { [weak self] in self?.assignRightBarButtons() }
        var usable = safe.insetBy(dx: edge, dy: 0)
        if case .owned(let rect)? = leading {
            // minXは配分結果のwidthから独立。現在のgroup.maxXを総予算から引かない。
            let right = usable.maxX
            usable.origin.x = max(safe.minX, rect.minX)
            usable.size.width = max(0, right - usable.minX)
        }
        if let measuredRight {
            usable.size.width = max(0, measuredRight - usable.minX)
        }
        guard usable.width > 0 else { return nil }
        let metrics = UIFontMetrics(forTextStyle: .headline)
        let titleFont = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        self.bookshelfTitleLabel.font = titleFont
        self.bookshelfTitleLabel.text = self.title
        let titleWidth = ceil(self.bookshelfTitleLabel.intrinsicContentSize.width)
        var center: CGRect?
        var centerSource = "app-leading-title"
        if let upper = NovelSpeakerUtility.UpperButtonBarLayout.upperTabBudget(viewController: self) {
            center = upper.occupied
            centerSource = "tree-upper"
        } else if #available(iOS 18.0, *),
           traitCollection.userInterfaceIdiom == .pad,
           traitCollection.horizontalSizeClass == .regular,
           !NovelSpeakerUtility.IsNeedOverrideTabBarTraits(),
           let tabs = tabBarController?.tabBar {
            let frame: CGRect? = tabs.window === window && !tabs.isHidden
                ? tabs.convert(tabs.bounds, to: bar) : nil
            if let frame, frame.intersects(bar.bounds), frame.minX > safe.minX,
               frame.maxX < safe.maxX, frame.width > 1 {
                center = frame
                centerSource = "public-tab-frame"
            } else {
                // 上部タブの公開tabBarが非接続になるOSでは、タイトルと余白から保守的に予約。
                // 正確な可視幅ではない。Dynamic Type/言語変更で見積もりも更新する。
                let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
                let itemPadding = metrics.scaledValue(for: 40, compatibleWith: traitCollection)
                let titles = tabs.items?.map { $0.title ?? "" } ?? []
                let estimate = titles.reduce(CGFloat(16)) {
                    $0 + ceil(($1 as NSString).size(withAttributes: [.font: font]).width) + itemPadding
                }
                let width = max(titleWidth, estimate)
                center = CGRect(x: safe.midX - width / 2, y: bar.bounds.minY,
                                width: width, height: bar.bounds.height)
                centerSource = "estimated-tab-titles"
            }
        }
        let searchPreferred = ceil(searchButton.unconstrainedIntrinsicContentSize.width)
        // 短い検索表示を優先し、空き幅が増えても伸ばさない。空文字時は intrinsic 幅を使う。
        let maximum = metrics.scaledValue(for: 88, compatibleWith: traitCollection)
        let signature = "safe=\(safe) usable=\(usable) center=\(String(describing: center)) source=\(centerSource) titleWidth=\(titleWidth) searchPreferred=\(searchPreferred) searchMaximum=\(maximum) category=\(traitCollection.preferredContentSizeCategory.rawValue) bootstrap=\(measuredRight == nil) leading=\(leading?.stabilityKey ?? "fallback")"
        return (usable, center, titleWidth, searchPreferred, maximum, signature)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // 回転完了時のNavigationBarで左右の予約幅を更新する。
        self.invalidateUpperButtonLayout()
        coordinator.animate(alongsideTransition: nil) { _ in
            self.assignRightBarButtons()
        }
    }

    func assignRightBarButtons() {
        guard !isAssigningUpperButtons else { return }
        isAssigningUpperButtons = true
        defer { isAssigningUpperButtons = false }
        guard let budget = self.upperButtonBudget() else { return }
        let spacing = max(0, CGFloat(NovelSpeakerUtility.GetBarButtonItemSpacing()))
        let layoutSignature = budget.signature + " spacing=\(spacing) edit=\(self.editToggleButton.title(for: .normal) ?? "")"
        guard self.isUpperRightButtonsChanged ||
              self.currentUpperButtonBarLayoutSignature != layoutSignature else { return }
        self.currentUpperButtonBarLayoutSignature = layoutSignature
        self.isUpperRightButtonsChanged = false
        let buttonSettingArray = RealmUtil.RealmBlock { (realm) -> [BookshelfViewButtonSetting] in
            guard let settingArray = RealmGlobalState.GetInstanceWith(realm: realm)?.GetBookshelfViewButtonSetting() else { return BookshelfViewButtonSetting.defaultSetting }
            return settingArray
        }
        var barButtonItemArray:[UIButton] = []
        for buttonSetting in buttonSettingArray {
            if buttonSetting.isOn == false { continue }
            switch buttonSetting.type {
            case .downloadStatus:
                let button = self.createBarButtonItem(image: UIImage(systemName: "waveform.badge.magnifyingglass"), action: #selector(self.downloadStatusButtonTapped), accessibilityLabel: NSLocalizedString("BookShelfTreeViewController_downloadStatusButton_AccessibilityLabel", comment: "ダウンロード状態の表示"))
                barButtonItemArray.append(button)
                break
            case .edit:
                barButtonItemArray.append(self.editToggleButton)
            case .switchFolder:
                barButtonItemArray.append(self.switchFolderButton)
            case .order:
                let button = self.createBarButtonItem(image: UIImage(systemName: "arrow.up.arrow.down"), action: #selector(self.sortTypeSelectButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfTableViewController_SortTypeSelectButton", comment: "sort"))
                barButtonItemArray.append(button)
            case .reload:
                let button = self.createBarButtonItem(image: UIImage(systemName: "arrow.clockwise"), action: #selector(self.refreshButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfTreeViewController_refreshButton_AccessibilityLabel", comment: "小説の更新確認"))
                barButtonItemArray.append(button)
            case .search:
                break
            case .iCloudPull:
                let button = self.createBarButtonItem(image: UIImage(systemName: "icloud.and.arrow.down"), action: #selector(self.iCloudPullButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfRATreeViewController_iCloudPullButton_VoiceOverText", comment: "iCloud上のデータの読み込みを開始"))
                button.isEnabled = RealmUtil.IsUseCloudRealm()
                self.iCloudPullButton = button
                barButtonItemArray.append(button)
            case .iCloudPush:
                let button = self.createBarButtonItem(image: UIImage(systemName: "icloud.and.arrow.up"), action: #selector(self.iCloudPushButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfRATreeViewController_iCloudPushButton_VoiceOverText", comment: "iCloudへのデータアップロードを開始"))
                button.isEnabled = RealmUtil.IsUseCloudRealm()
                self.iCloudPushButton = button
                barButtonItemArray.append(button)
            case .stopDownload:
                let button = self.createBarButtonItem(image: UIImage(systemName: "pause.circle"), action: #selector(self.stopDownloadButtonClicked), accessibilityLabel: NSLocalizedString("BookShelfRATreeViewController_stopDownloadButton_VoiceOverText", comment: "ダウンロードを停止"))
                self.stopDownloadButton = button
                barButtonItemArray.append(button)
            case .multiSelect:
                let button = self.createBarButtonItem(image: UIImage(systemName: "checkmark.square"), action: #selector(self.toggleCheckboxesButtonTapped), accessibilityLabel: NSLocalizedString("BookShelfTreeViewController_ToggleCheckboxButton_AccessibilityLabel", comment: "選択"))
                self.toggleCheckboxButton = button
                self.updateChecboxButtonImage()
                barButtonItemArray.append(button)
                break
            }
        }
        let allButtons = barButtonItemArray
        // 画像ボタンは28pt固定、文字ボタンは現在の文字幅で見積もる。
        let widths = allButtons.map { button -> CGFloat in
            if button === self.editToggleButton {
                return ceil(max(0, button.intrinsicContentSize.width))
            }
            return 28
        }
        let allocation = UpperButtonBarBudget.allocate(
            usable: budget.usable, center: budget.center, titleWidth: budget.titleWidth,
            searchPreferred: budget.searchPreferred, searchMaximum: budget.searchMaximum,
            filterWidth: 36, gap: 12, buttonWidths: widths, spacing: spacing)
        let selection = budget.signature.contains("bootstrap=true")
            ? UpperButtonBarBudget.select(widths: widths, spacing: spacing, available: 28)
            : allocation.selection
        self.searchButton.maxWidth = allocation.searchWidth
        if let constraint = self.searchWidthConstraint {
            constraint.constant = allocation.searchWidth
        } else {
            let constraint = self.searchButton.widthAnchor.constraint(equalToConstant: allocation.searchWidth)
            constraint.priority = UILayoutPriority(999)
            constraint.isActive = true
            self.searchWidthConstraint = constraint
        }
        self.assignLeftBarButtons(showsInlineTitle: budget.center == nil,
                                  searchWidth: allocation.searchWidth, titleWidth: budget.titleWidth)
        var visibleButtons = Array(allButtons[selection.visible])
        let overflowButtons = Array(allButtons[selection.overflow])
        if !overflowButtons.isEmpty {
            let actions = overflowButtons.map { button in
                UIAction(title: button.accessibilityLabel ?? button.title(for: .normal) ?? "",
                         image: button.image(for: .normal),
                         attributes: button.isEnabled ? [] : [.disabled]) { _ in
                    button.sendActions(for: .touchUpInside)
                }
            }

            let menu = UIMenu(children: actions)

            let moreButton = UIButton(type: .system)
            moreButton.setImage(UIImage(systemName: "ellipsis"), for: .normal)
            moreButton.menu = menu
            moreButton.showsMenuAsPrimaryAction = true
            moreButton.accessibilityLabel = NSLocalizedString("SpeechViewController_moreButton_AccessibilityLabel", comment: "隠れたメニュー項目を表示する")
            // 他のボタンと同じ 28pt 固定にする。これが無いと「…」だけ intrinsic 幅
            // (Dynamic Type で変動)になり、幅見積もり(28pt×個数)と実レイアウトがズレる。
            moreButton.translatesAutoresizingMaskIntoConstraints = false
            let moreWidthConstraint = moreButton.widthAnchor.constraint(equalToConstant: 28)
            moreWidthConstraint.priority = UILayoutPriority(999)
            let moreHeightConstraint = moreButton.heightAnchor.constraint(equalToConstant: 28)
            moreHeightConstraint.priority = UILayoutPriority(999)
            NSLayoutConstraint.activate([moreWidthConstraint, moreHeightConstraint])

            visibleButtons.insert(moreButton, at: 0)
        }

        let container: UIView
        let stack: UIStackView
        let isNewContainer = self.upperButtonContainerView == nil
        if let existingContainer = self.upperButtonContainerView,
           let existingStack = self.upperButtonStackView {
            container = existingContainer
            stack = existingStack
            for button in stack.arrangedSubviews {
                stack.removeArrangedSubview(button)
                button.removeFromSuperview()
            }
        } else {
            container = UIView()
            container.translatesAutoresizingMaskIntoConstraints = false
            stack = UIStackView()
            stack.axis = .horizontal
            stack.alignment = .center
            stack.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(stack)
            let width = container.widthAnchor.constraint(equalToConstant: selection.width)
            width.priority = UILayoutPriority(999)
            width.isActive = true
            self.upperButtonWidthConstraint = width
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.topAnchor.constraint(equalTo: container.topAnchor),
                stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            self.upperButtonContainerView = container
            self.upperButtonStackView = stack
        }
        stack.spacing = spacing
        self.upperButtonWidthConstraint?.constant = selection.width
        for button in visibleButtons { stack.addArrangedSubview(button) }
        // customViewとbar itemは保持し、内容と幅だけを更新する。
        guard isNewContainer else { return }
        let barItem = UIBarButtonItem(customView: container)
        if #available(iOS 26.0, *) {
            // iOS 26以降は、1個の customView を右BarButtonItemに入れると、
            // NavigationBarがそれ全体をシステムの「…」へ折りたたむことがある。
            // 内部のUIButton/UIMenuはUIKitから見えないため、その「…」からは操作できない。
            // pinnedTrailingGroup はシステムoverflowの対象外なので、ボタン群を一体のまま
            // 上部右端へ固定する。
            self.navigationItem.rightBarButtonItem = nil
            self.navigationItem.pinnedTrailingGroup = UIBarButtonItemGroup.fixedGroup(representativeItem: nil, items: [barItem])
        } else {
            self.navigationItem.rightBarButtonItem = barItem
        }
    }

    func assignLeftBarButtons(showsInlineTitle: Bool, searchWidth: CGFloat, titleWidth: CGFloat) {
        // 幅は内部の配置結果ではなく、今回の配分値から直接渡す。
        let width = searchWidth + 8 + 28 + (showsInlineTitle ? 12 + titleWidth : 0)
        if leadingStack == nil {
            let filter = self.createBarButtonItem(
                image: UIImage(systemName: "line.3.horizontal.decrease.circle"),
                action: #selector(self.filterButtonClicked),
                accessibilityLabel: NSLocalizedString("BookShelfTreeViewController_FilterButton_AccessibilityLabel", comment: "絞り込み"))
            self.filterButton = filter
            let stack = UIStackView(arrangedSubviews: [self.searchButton, filter, self.bookshelfTitleLabel])
            stack.axis = .horizontal
            stack.alignment = .center
            stack.spacing = 8
            stack.setCustomSpacing(12, after: filter)
            self.bookshelfTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            self.bookshelfTitleLabel.accessibilityTraits = .header
            self.leadingStack = stack
            let container = UIView()
            container.translatesAutoresizingMaskIntoConstraints = false
            stack.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(stack)
            let widthConstraint = container.widthAnchor.constraint(equalToConstant: width)
            widthConstraint.priority = UILayoutPriority(999)
            widthConstraint.identifier = "BookshelfLeadingWidth"
            NSLayoutConstraint.activate([
                widthConstraint,
                stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                stack.topAnchor.constraint(equalTo: container.topAnchor),
                stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            self.leadingContainer = container
            self.leadingWidthConstraint = widthConstraint
            let item = UIBarButtonItem(customView: container)
            if #available(iOS 27.0, *) {
                // 優先度は省略禁止ではない。省略時の操作も下のmenuRepresentationで用意する。
                item.visibilityPriority = .high
            }
            if #available(iOS 16.0, *) {
                // fixedはカスタマイズによる移動/削除を禁止する指定であり、固定表示ではない。
                let group = UIBarButtonItemGroup.fixedGroup(representativeItem: nil, items: [item])
                self.navigationItem.leadingItemGroups = [group]
                self.updateLeadingMenuRepresentation()
            } else {
                self.navigationItem.leftBarButtonItem = item
            }
            self.updateFilterButtonState()
        }
        self.bookshelfTitleLabel.isHidden = !showsInlineTitle
        self.leadingWidthConstraint?.constant = width
        if showsInlineTitle {
            // title文字列自体は残し、次画面の戻るボタンやアクセシビリティに利用できるようにする。
            if navigationItem.titleView !== suppressedTitleView {
                navigationItem.titleView = suppressedTitleView
            }
        } else if navigationItem.titleView === suppressedTitleView {
            navigationItem.titleView = nil
        }
    }

    /// customViewの内部のUIButtonはUIKitの自動メニューには展開されないため明示する。
    private func updateLeadingMenuRepresentation() {
        guard #available(iOS 16.0, *),
              let group = navigationItem.leadingItemGroups.first else { return }
        let search = UIAction(
            title: NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索"),
            image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                guard let self = self else { return }
                self.searchButtonClicked(sender: self.searchButton)
            }
        let filter = UIAction(
            title: filterButton?.accessibilityLabel ?? NSLocalizedString("BookShelfTreeViewController_FilterButton_AccessibilityLabel", comment: "絞り込み"),
            image: filterButton?.image(for: .normal)) { [weak self] _ in
                guard let self = self else { return }
                self.filterButtonClicked(sender: self.filterButton as Any)
            }
        group.menuRepresentation = UIMenu(options: .displayInline, children: [search, filter])
    }

    func assinButtons() {
        assignRightBarButtons()
    }

    func showVersionUpNotice(){
        NiftyUtility.EasyDialogBuilder(self)
            .title(title: NSLocalizedString("BookShelfTableViewController_AnnounceNewViersion", comment: "アップデートされました"))
            .textView(content: NSLocalizedString("BookShelfTableViewController_AnnounceNewVersionMessage", comment: "Version 1.1.2\r\n..."), heightMultiplier: 0.63)
            .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback: { dialog in
                dialog.dismiss(animated: true, completion: nil)
                RealmUtil.RealmBlock { (realm) -> Void in
                    guard let globalState = RealmGlobalState.GetInstanceWith(realm: realm) else { return }
                    if globalState.isOpenRecentNovelInStartTime {
                        if let lastReadNovel = RealmGlobalState.GetLastReadNovel(realm: realm) {
                            self.pushNextView(novelID: lastReadNovel.novelID, isNeedSpeech: false, isNeedUpdateReadDate: false)
                        }
                    }
                }
            })
            .build(isForMessageDialog: true).show()
    }

    func addQueueToNovelDownload(novelArray:ThreadSafeReference<Results<RealmNovel>>) {
        func queue(completion:(()->Void)? = nil) {
            DispatchQueue.global(qos: .userInitiated).async {
                NovelDownloadQueue.shared.addQueueArray(novelArray: novelArray)
                completion?()
            }
        }
        if NovelSpeakerUtility.IsNotDisplayUpdateCheckDialog() {
            queue()
            return
        }
        DispatchQueue.main.async {
            NiftyUtility.EasyDialogOneButtonWithSwitch(viewController: self, title: nil, message: NSLocalizedString("BookShelfTreeViewController_refreshButtonClicked_startingDownload_dialog", comment: "更新確認を開始しています"), switchMessage: NSLocalizedString("BookShelfTreeViewController_refreshButtonClicked_startingDownload_dialog_neverAskMeSwitch", comment: "以降このダイアログを出さない"), button1Title: nil, button1Action: { isNeverAskMe in
                NovelSpeakerUtility.SetIsNotDisplayUpdateCheckDialog(IsDisplay: isNeverAskMe)
            }, completion: { dialog in
                queue() {
                    DispatchQueue.main.async {
                        dialog.dismiss(animated: false)
                    }
                }
            })
        }
    }
    func addQueueToNovelDownload(novelIDArray:[String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let novels = RealmNovel.SearchNovelWith(realm: realm, novelIDArray: novelIDArray) else { return }
                self.addQueueToNovelDownload(novelArray: ThreadSafeReference(to: novels))
            }
        }
    }
    func addQueueToNovelDownloadAllNovels() {
        DispatchQueue.global(qos: .userInitiated).async {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let novels = RealmNovel.GetAllObjectsWith(realm: realm)?.filter("isNotNeedUpdateCheck = false") else { return }
                self.addQueueToNovelDownload(novelArray: ThreadSafeReference(to: novels))
            }
        }
    }

    @objc func refreshButtonClicked(sender: Any) {
        self.addQueueToNovelDownloadAllNovels()
    }
    
    @objc func iCloudPullButtonClicked(sender: Any) {
        if RealmUtil.IsUseCloudRealm() {
            DispatchQueue.main.async {
                RealmUtil.CloudPull()
                NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("BookShelfRATreeViewController_iCloudPullButton_Clicked", comment: "iCloud上のデータの再ダウンロードを開始しました。"), buttonTitle: nil, buttonAction: nil)
            }
        }
    }
    @objc func iCloudPushButtonClicked(sender: Any) {
        if RealmUtil.IsUseCloudRealm() {
            DispatchQueue.main.async {
                RealmUtil.CloudPush()
                NiftyUtility.EasyDialogOneButton(viewController: self, title: nil, message: NSLocalizedString("BookShelfRATreeViewController_iCloudPushButton_Clicked", comment: "iCloudへのデータのアップロードを開始しました。"), buttonTitle: nil, buttonAction: nil)
            }
        }
    }
    @objc func stopDownloadButtonClicked(sender: Any) {
        NovelDownloadQueue.shared.downloadStop()
    }
    
    func assignCloudPullPushButtonStatus() {
        let isEnabled = RealmUtil.IsUseCloudRealm()
        self.iCloudPullButton.isEnabled = isEnabled
        self.iCloudPushButton.isEnabled = isEnabled
    }
    
    func isFolderExpanded() -> Bool {
        for cellData in self.displayDataArray {
            if cellData.isExpanded && cellData.childrens?.count ?? 0 > 0 {
                return true
            }
        }
        return false
    }
    
    @objc func switchFolderButtonClicked(sender:Any) {
        DispatchQueue.main.async {
            let isExpanded = self.isFolderExpanded()
            let doExpand = !isExpanded
            for node in self.displayDataArray {
                node.isExpanded = doExpand
            }
            if doExpand {
                self.setExpandIcon()
            }else{
                self.setCollapseIcon()
            }
            self.tableView.reloadData()
        }
    }

    func getDisplayStringToSortTypeDictionary() -> [String:NarouContentSortType]{
        return [
            //NSLocalizedString("BookShelfTableViewController_SortTypeNcode", comment: "Ncode順"): NarouContentSortType.ncode
            NSLocalizedString("BookShelfTableViewController_SortTypeWriter", comment: "作者名順"): NarouContentSortType.Writer
            , NSLocalizedString("BookShelfTableViewController_SortTypeNovelName", comment: "小説名順"): NarouContentSortType.Title
            , NSLocalizedString("BookShelfTableViewController_SortTypeUpdateDate", comment: "更新順"): NarouContentSortType.NovelUpdatedAt
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeFolder", comment: "自作フォルダ順"): NarouContentSortType.SelfCreatedFolder
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeKeywardTag", comment: "タグ名順"): NarouContentSortType.KeywordTag
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeUpdateDateWithFilder", comment: "最終ダウンロード順(フォルダ分類版)"): NarouContentSortType.NovelUpdatedAtWithFolder
            , NSLocalizedString("BookShelfRATreeViewController_StoryTypeLastReadDate", comment: "小説を開いた日時順"): NarouContentSortType.LastReadDate
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeLikeLevel", comment: "お気に入り順"): NarouContentSortType.LikeLevel
            , NSLocalizedString("BookShelfRATreeViewController_SorteTypeWebSite", comment: "Webサイト順"): NarouContentSortType.WebSite
            , NSLocalizedString("BookShelfRATreeViewController_SorteTypeCreatedDate", comment: "本棚登録順"): NarouContentSortType.CreatedDate
            , NSLocalizedString("BookShelfRATreeViewController_SortTypePageCount", comment: "ページ数順"): NarouContentSortType.PageCount
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeLastReadDateWithFolder", comment: "小説を開いた日時順(フォルダ分類版)"): NarouContentSortType.LastReadDateWithFolder
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeUnreadChapterCount", comment: "未読章数別"): NarouContentSortType.UnreadChapterCount
            , NSLocalizedString("BookShelfRATreeViewController_SortTypeAppleWatchTransferState", comment: "Apple Watch転送状況別"): NarouContentSortType.AppleWatchTransferState
        ]
    }

    func getCurrentSortTypeDisplayString() -> String {
        return RealmUtil.RealmBlock { (realm)  -> String in
            let dic = getDisplayStringToSortTypeDictionary()
            guard let sortType = RealmGlobalState.GetInstanceWith(realm: realm)?.bookShelfSortType else { return "-" }
            for (key, type) in dic {
                if type == sortType {
                    return key
                }
            }
            return "-"
        }
    }
    
    func convertDisplayStringToSortType(key: String) -> NarouContentSortType {
        let dic = getDisplayStringToSortTypeDictionary()
        if let type = dic[key] {
            return type
        }
        return NarouContentSortType.NovelUpdatedAt
    }

    @objc func sortTypeSelectButtonClicked(sender:Any) {
        let selectTargets = getDisplayStringToSortTypeDictionary().map({ (arg0) -> String in
            let (key, _) = arg0
            return key
        }).sorted(by: { (a:String, b:String) -> Bool in
            a < b
        })
        func finish(result:String?) {
            guard let selectedText = result else { return }
            let sortType = self.convertDisplayStringToSortType(key: selectedText)
            DispatchQueue.global(qos: .userInteractive).async {
                let isChanged = RealmUtil.RealmBlock { (realm) -> Bool in
                    if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                        let prevSortType = globalState.bookShelfSortType
                        RealmUtil.WriteWith(realm: realm) { (realm) -> Void in
                            globalState.bookShelfSortType = sortType
                        }
                        return sortType != prevSortType
                    }
                    return false
                }
                if isChanged {
                    self.reloadAllData(doScroll: true)
                    // Watch の本棚もこの並び順に追従しているので、変更を即座に送っておく
                    WatchSessionCoordinator.shared.pushContextSoon()
                }
            }
        }
        EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: { (vc) in
            let section = Section()
            for target in selectTargets {
                section <<< LabelRow() {
                    $0.title = target
                    $0.cell.textLabel?.numberOfLines = 0
                    $0.cell.accessibilityTraits = .button
                }.onCellSelection({ (_, row) in
                    finish(result: target)
                    vc.close(animated: true, completion: nil)
                })
            }
            section <<< ButtonRow() {
                $0.title = "Cancel"
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.accessibilityTraits = .button
            }.onCellSelection({ (_, _) in
                finish(result: nil)
                vc.close(animated: true, completion: nil)
            })
            vc.form +++ section
        }, parentViewController: self, animated: true, completion: nil)
    }
    
    @objc func searchButtonClicked(sender:Any) {
        let assignNewSearchText = { (dialog:EasyDialog) in
            let filterTextField = dialog.view.viewWithTag(100) as! UITextField
            let newFilterString = filterTextField.text ?? ""
            if self.searchText == newFilterString {
                dialog.dismiss(animated: false, completion: nil)
                return
            }
            self.searchText = newFilterString
            if newFilterString == "" {
                self.searchButton.setTitle(NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索"), for: .normal)
                //self.searchButton.title = NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索")
                //self.searchButton.accessibilityLabel = NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索")
            }else{
                self.searchButton.setTitle(NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索") + "(" + newFilterString + ")", for: .normal)
                //self.searchButton.title = NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索") + "(" + newFilterString + ")"
                let format = NSLocalizedString("BookShelfTableViewController_AccessibilitySearchFormat", comment: "%1$@ を検索中")
                let message = String(format: format, newFilterString)
                self.searchButton.accessibilityLabel = message
            }
            DispatchQueue.global(qos: .userInteractive).async {
                self.reloadAllData(doScroll: true)
            }
            // ボタンタイトル変更で幅が変わるので、ナビバーに再レイアウトさせる(タッチ判定ずれ対策)
            self.invalidateUpperButtonLayout()
            self.assinButtons()
            dialog.dismiss(animated: false, completion: nil)
        }
        if let parent = self.parent {
            NiftyUtility.EasyDialogBuilder(parent)
            .title(title: NSLocalizedString("BookShelfTableViewController_SearchTitle", comment: "検索"))
            .label(text: NSLocalizedString("BookShelfTableViewController_SearchMessage", comment: "小説名 と 作者名 が対象となります"), textAlignment: .left)
            .textField(tag: 100, placeholder: nil, content: searchText, keyboardType: .default, secure: false, focusKeyboard: true, borderStyle: UITextField.BorderStyle.none, clearButtonMode: .always, shouldReturnEventHandler: assignNewSearchText)
            .addButton(title: NSLocalizedString("BookShelfTableViewController_SearchClear", comment: "クリア"), callback: { (dialog) in
                let filterTextField = dialog.view.viewWithTag(100) as! UITextField
                filterTextField.text = ""
                assignNewSearchText(dialog)
            })
            .addButton(title: NSLocalizedString("OK_button", comment: "OK"), callback:assignNewSearchText)
            .build().show()
        }
    }

    private var filterButton: UIButton?

    /// 絞り込みの適用状態をボタンアイコンへ反映する。
    /// navigationItem.prompt でのサマリー表示は「iPhoneで回転するまで出ない」
    /// 「出ると先頭の小説が隠れる」「iPadで上部タブ表示と重なる」問題があったため使わない。
    /// 適用中の表示はアイコンの塗りつぶしと VoiceOver 用ラベルのみとする
    func updateFilterButtonState() {
        DispatchQueue.main.async {
            let isActive = self.bookShelfFilterCondition.isActive
            self.filterButton?.setImage(UIImage(systemName: isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"), for: .normal)
            self.filterButton?.accessibilityLabel = isActive ? self.filterSummaryText() : NSLocalizedString("BookShelfTreeViewController_FilterButton_AccessibilityLabel", comment: "絞り込み")
            self.updateLeadingMenuRepresentation()
            self.navigationItem.prompt = nil
        }
    }

    func filterSummaryText() -> String {
        let condition = self.bookShelfFilterCondition
        var parts:[String] = []
        switch condition.unread {
        case .none: break
        case .hasUnread: parts.append(NSLocalizedString("BookShelfTreeViewController_FilterPopup_UnreadHasUnread", comment: "未読あり"))
        case .caughtUp: parts.append(NSLocalizedString("BookShelfTreeViewController_FilterPopup_UnreadCaughtUp", comment: "未読なし"))
        }
        if condition.likedOnly {
            parts.append(NSLocalizedString("BookShelfTreeViewController_FilterPopup_LikedOnly", comment: "お気に入りのみ"))
        }
        switch condition.watch {
        case .none: break
        case .transferred: parts.append(NSLocalizedString("BookShelfRATreeViewController_WatchBucket_Transferred", comment: "Apple Watchに転送済み"))
        case .notTransferred: parts.append(NSLocalizedString("BookShelfTreeViewController_FilterPopup_WatchNotTransferred", comment: "Watch未転送"))
        }
        return NSLocalizedString("BookShelfTreeViewController_FilterPopup_SummaryPrefix", comment: "絞り込み: ") + parts.joined(separator: NSLocalizedString("BookShelfTreeViewController_FilterPopup_SummarySeparator", comment: "・"))
    }

    @objc func filterButtonClicked(sender:Any) {
        // シート内での編集は一時変数に対して行い、「適用」で初めて反映する。
        // 絞り込み状態は検索文字列と同じく永続化しない(アプリ再起動で解除される)
        var condition = self.bookShelfFilterCondition
        let noSelection = NSLocalizedString("BookShelfTreeViewController_FilterPopup_NoSelection", comment: "指定なし")
        let hasUnread = NSLocalizedString("BookShelfTreeViewController_FilterPopup_UnreadHasUnread", comment: "未読あり")
        let caughtUp = NSLocalizedString("BookShelfTreeViewController_FilterPopup_UnreadCaughtUp", comment: "未読なし")
        let watchTransferred = NSLocalizedString("BookShelfTreeViewController_FilterPopup_WatchTransferred", comment: "転送済み")
        let watchNotTransferred = NSLocalizedString("BookShelfTreeViewController_FilterPopup_WatchNotTransferredSegment", comment: "未転送")
        EurekaPopupViewController.RunSimplePopupViewController(formSetupMethod: { (epvc) in
            let section = Section(NSLocalizedString("BookShelfTreeViewController_FilterPopup_Title", comment: "絞り込み"))
            let countRow = LabelRow() {
                $0.title = ""
                $0.cell.textLabel?.numberOfLines = 0
                $0.cell.textLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
            }
            func updateCountRow() {
                // ツリーを作らず件数だけ数える軽量パスなので、条件変更のたびに呼んでも安価
                let count = self.countNovelsForFilterPreview(condition: condition)
                let format = NSLocalizedString("BookShelfTreeViewController_FilterPopup_CountFormat", comment: "対象: %d冊")
                countRow.title = String(format: format, count)
                countRow.updateCell()
            }
            section <<< SegmentedRow<String>() {
                $0.title = NSLocalizedString("BookShelfTreeViewController_FilterPopup_Unread", comment: "未読")
                $0.options = [noSelection, hasUnread, caughtUp]
                switch condition.unread {
                case .none: $0.value = noSelection
                case .hasUnread: $0.value = hasUnread
                case .caughtUp: $0.value = caughtUp
                }
            }.onChange({ (row) in
                switch row.value {
                case hasUnread: condition.unread = .hasUnread
                case caughtUp: condition.unread = .caughtUp
                default: condition.unread = .none
                }
                updateCountRow()
            })
            section <<< SwitchRow() {
                $0.title = NSLocalizedString("BookShelfTreeViewController_FilterPopup_LikedOnly", comment: "お気に入りのみ")
                $0.value = condition.likedOnly
            }.onChange({ (row) in
                condition.likedOnly = row.value ?? false
                updateCountRow()
            })
            // Apple Watch の軸は非所持者には出さない。出す場合も最下段(所持者の方が少数派のため)
            if WatchSessionCoordinator.isWatchPaired {
                section <<< SegmentedRow<String>() {
                    $0.title = "Apple Watch"
                    $0.options = [noSelection, watchTransferred, watchNotTransferred]
                    switch condition.watch {
                    case .none: $0.value = noSelection
                    case .transferred: $0.value = watchTransferred
                    case .notTransferred: $0.value = watchNotTransferred
                    }
                }.onChange({ (row) in
                    switch row.value {
                    case watchTransferred: condition.watch = .transferred
                    case watchNotTransferred: condition.watch = .notTransferred
                    default: condition.watch = .none
                    }
                    updateCountRow()
                })
            }
            section <<< countRow
            epvc.form +++ section
            let buttonSection = Section()
            buttonSection <<< ButtonRow() {
                $0.title = NSLocalizedString("BookShelfTreeViewController_FilterPopup_Apply", comment: "適用")
                $0.cell.accessibilityTraits = .button
            }.onCellSelection({ (_, _) in
                epvc.close(animated: true) {
                    self.bookShelfFilterCondition = condition
                    self.updateFilterButtonState()
                    DispatchQueue.global(qos: .userInteractive).async {
                        self.reloadAllData(doScroll: true)
                    }
                }
            })
            buttonSection <<< ButtonRow() {
                $0.title = NSLocalizedString("BookShelfTreeViewController_FilterPopup_Clear", comment: "絞り込みを解除")
                $0.cell.accessibilityTraits = .button
            }.onCellSelection({ (_, _) in
                epvc.close(animated: true) {
                    self.bookShelfFilterCondition = BookShelfFilterCondition()
                    self.updateFilterButtonState()
                    DispatchQueue.global(qos: .userInteractive).async {
                        self.reloadAllData(doScroll: true)
                    }
                }
            })
            buttonSection <<< ButtonRow() {
                $0.title = NSLocalizedString("Cancel_button", comment: "Cancel")
                $0.cell.accessibilityTraits = .button
            }.onCellSelection({ (_, _) in
                epvc.close(animated: true, completion: nil)
            })
            epvc.form +++ buttonSection
            updateCountRow()
        }, parentViewController: self, animated: true, completion: nil)
    }

    func showNovelInformation(novelID:String) {
        let nextViewController = NovelDetailViewController()
        nextViewController.novelID = novelID
        self.navigationController?.pushViewController(nextViewController, animated: true)
    }

    // 次のビューに飛ばします。
    func pushNextView(novelID:String, isNeedSpeech: Bool, isNeedUpdateReadDate: Bool){
        if let error = NovelDownloader.flushWritePool(novelID: novelID) {
            NovelDownloader.reportWriteFailure(error, novelID: novelID)
        }
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let novel = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) else { return }
            guard let story = novel.readingChapterWith(realm: realm) ?? novel.firstChapterWith(realm: realm) else {
                let targetChapterNumber = RealmStoryBulk.StoryIDToChapterNumber(storyID: novel.m_readingChapterStoryID)
                let (novelCount, _, _) = RealmStoryBulk.CountStoryFor(realm: realm, novelID: novel.novelID)
                guard novelCount > 0 else {
                    if novel.type == .URL {
                        DispatchQueue.main.async {
                            NiftyUtility.EasyDialogForButton(
                                viewController: self,
                                title: nil,
                                message: NSLocalizedString("BookShelfRATreeViewController_ConifirmDownloadNovelStartBecauseNoStory", comment: "本文が何も読み込まれていないようです。この小説の再ダウンロードを試みますか？"),
                                button1Title: nil,
                                button1Action: nil,
                                button2Title: NSLocalizedString("Cancel_button", comment: "Cancel"),
                                button2Action: nil,
                                button3Title: NSLocalizedString("BookShelfRATreeViewController_ShowNovelInformationButtonTitle", comment: "小説情報を表示する"),
                                button3Action: { self.showNovelInformation(novelID: novelID) },
                                button4Title: NSLocalizedString("BookShelfRATreeViewController_ConifirmDownloadNovelStartBecauseFewStoryNumber_OK", comment: "ダウンロードする"), // OK
                                button4Action: {
                                    NovelDownloadQueue.shared.addQueue(novelID: novelID)
                            })
                        }
                    }
                    return
                }
                //print("targetChapterNumber: \(targetChapterNumber), novelList.count: \(novelList.count)")
                if novelCount < targetChapterNumber {
                    DispatchQueue.main.async {
                        NiftyUtility.EasyDialogTwoButton(
                            viewController: self,
                            title: nil,
                            message: NSLocalizedString("BookShelfRATreeViewController_ConifirmDownloadNovelStartBecauseFewStoryNumber", comment: "読み上げ位置がダウンロードされていない章を示しています。この小説の追加の章のダウンロードを試みますか？"),
                            button1Title: NSLocalizedString("BookShelfRATreeViewController_ConifirmDownloadNovelStartBecauseFewStoryNumber_OpenFirstStory", comment: "最初の章を開く"),
                            button1Action: {
                                RealmUtil.RealmBlock { (realm) -> Void in
                                    if let nextViewStoryID = RealmNovel.SearchNovelWith(realm: realm, novelID: novelID)?.firstChapterWith(realm: realm)?.storyID {
                                        self.PushToNovelSpeechViewController(nextViewStoryID: nextViewStoryID, isNextViewNeedResumeSpeech: isNeedSpeech, isNextViewNeedUpdateReadDate: isNeedUpdateReadDate)
                                        return
                                    }
                                }
                        },
                            button2Title: NSLocalizedString("BookShelfRATreeViewController_ConifirmDownloadNovelStartBecauseFewStoryNumber_OK", comment: "ダウンロードする"),
                            button2Action: {
                                NovelDownloadQueue.shared.addQueue(novelID: novelID)
                        })
                    }
                    return
                }
                if let story = novel.firstChapterWith(realm: realm) {
                    self.PushToNovelSpeechViewController(nextViewStoryID: story.storyID, isNextViewNeedResumeSpeech: isNeedSpeech, isNextViewNeedUpdateReadDate: isNeedUpdateReadDate)
                }
                return
            }
            PushToNovelSpeechViewController(nextViewStoryID: story.storyID, isNextViewNeedResumeSpeech: isNeedSpeech, isNextViewNeedUpdateReadDate: isNeedUpdateReadDate)
        }
    }
    
    func PushToNovelSpeechViewController(nextViewStoryID: String, isNextViewNeedResumeSpeech:Bool, isNextViewNeedUpdateReadDate: Bool) {
        self.nextViewStoryID = nextViewStoryID
        self.isNextViewNeedResumeSpeech = isNextViewNeedResumeSpeech
        self.isNextViewNeedUpdateReadDate = isNextViewNeedUpdateReadDate
        RealmUtil.RealmBlock { realm in
            let viewType = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultDisplaySettingWith(realm: realm)?.viewType ?? RealmDisplaySetting.ViewType.normal
            switch viewType {
            case .normal:
                self.performSegue(withIdentifier: "bookShelfToReaderSegue", sender: self)
            case .webViewVertical, .webViewHorizontal, .webViewOriginal, .webViewVertical2Column:
                self.performSegue(withIdentifier: "bookShelfToWebViewReaderSegue", sender: self)
            }
        }
    }
    
    static func LoadWebPageOnWebImportTab(url:URL) {
        guard let instance = instance else { return }
        DispatchQueue.main.async {
            /// XXX TODO: 謎の数字 2 が書いてある。WKWebView のタブの index なんだけども、なろう検索タブが消えたりすると変わるはず……
            let targetTabIndex = 2
            guard let viewController = instance.tabBarController?.viewControllers?[targetTabIndex] as? ImportFromWebPageViewController else { return }
            viewController.load(url: url)
            instance.tabBarController?.selectedIndex = targetTabIndex
        }
    }
    static func ReloadWebPageOnWebImportTab() {
        guard let instance = instance else { return }
        DispatchQueue.main.async {
            /// XXX TODO: 謎の数字 2 が書いてある。WKWebView のタブの index なんだけども、なろう検索タブが消えたりすると変わるはず……
            let targetTabIndex = 2
            guard let viewController = instance.tabBarController?.viewControllers?[targetTabIndex] as? ImportFromWebPageViewController else { return }
            viewController.reloadWebView()
        }
    }
    static func OpenNovelOnBookShelf(novelID:String){
        guard let instance = instance else { return  }
        DispatchQueue.main.async {
            return RealmUtil.RealmBlock { realm in
                guard RealmNovel.SearchNovelWith(realm: realm, novelID: novelID) != nil else { return }
                let targetTabIndex = 0
                guard let navigationController = instance.tabBarController?.viewControllers?[targetTabIndex] as? UINavigationController, let bookShelfTreeViewController = navigationController.viewControllers.first as? BookShelfTreeViewController else {
                    return
                }
                navigationController.popToRootViewController(animated: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute:{
                    bookShelfTreeViewController.pushNextView(novelID: novelID, isNeedSpeech: false, isNeedUpdateReadDate: true)
                    instance.tabBarController?.selectedIndex = targetTabIndex
                })
            }
        }
    }
    
    static func RefreshBookshelf() {
        guard let instance = instance else { return }
        DispatchQueue.main.async {
            instance.tableView.reloadData()
        }
    }
}
