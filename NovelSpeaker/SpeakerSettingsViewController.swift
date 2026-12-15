//
//  SpeakSettingsViewController.swift
//  NovelSpeaker
//
//  Created by 飯村卓司 on 2019/05/12.
//  Copyright © 2019 IIMURA Takuji. All rights reserved.
//

import UIKit
#if !targetEnvironment(macCatalyst)
import class SwiftUI.UIHostingController
#endif
import Eureka
import AVFoundation
import RealmSwift

#if !targetEnvironment(macCatalyst)
final class IrodoriFallbackCell: Cell<String>, CellType {
    let descriptionLabel=UILabel(), noteLabel=UILabel()
    override func setup() {
        super.setup();textLabel?.isHidden=true;detailTextLabel?.isHidden=true;height={UITableView.automaticDimension}
        let title=UILabel();title.text=NSLocalizedString("IrodoriFallback_Title",comment:"");title.numberOfLines=0
        descriptionLabel.textAlignment = .right;descriptionLabel.numberOfLines=0
        let line=UIStackView(arrangedSubviews:[title,descriptionLabel]);line.axis = .horizontal;line.spacing=12;line.distribution = .fillEqually
        noteLabel.text=NSLocalizedString("IrodoriUI_FallbackShortHelp",comment:"");noteLabel.numberOfLines=0;noteLabel.textColor = .secondaryLabel;noteLabel.font = .preferredFont(forTextStyle:.caption1)
        for label in [title,descriptionLabel,noteLabel]{label.adjustsFontForContentSizeCategory=true}
        let stack=UIStackView(arrangedSubviews:[line,noteLabel]);stack.axis = .vertical;stack.spacing=5;stack.translatesAutoresizingMaskIntoConstraints=false;contentView.addSubview(stack)
        let guide=contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:guide.leadingAnchor),stack.trailingAnchor.constraint(equalTo:guide.trailingAnchor),stack.topAnchor.constraint(equalTo:guide.topAnchor,constant:4),stack.bottomAnchor.constraint(equalTo:guide.bottomAnchor,constant:-4)])
    }
    override func update(){super.update();descriptionLabel.text=row.value;accessoryType = .disclosureIndicator;selectionStyle = .default}
}
final class IrodoriFallbackRow: Row<IrodoriFallbackCell>, RowType {
    required init(tag: String?) { super.init(tag: tag) }
}
#endif

struct SpeakerSettingsSummary: Equatable {
    let id: String
    let name: String
    let title: String
    let accessibilityTitle: String
    let engine: String
    let voice: String
    let people: [String]
    let searchKey: String
    init(setting: RealmSpeakerSetting, standardID: String?, engine: String, voice: String, people: [String]) {
        self.id=setting.name;self.name=setting.displayTitle(standardID: standardID);self.engine=engine;self.voice=voice;self.people=people
        title=setting.markedDisplayTitle(standardID: standardID)
        accessibilityTitle=setting.markedDisplayTitle(standardID: standardID, forAccessibility: true)
        searchKey=Self.fold(([name,engine,voice]+people).joined(separator:" "))
    }
    static func engineDisplayName(forStoredType type: String) -> String {
        // Unknown legacy types are read by the OS voice. Never expose a
        // persisted engine implementation name in the speaker subtitle.
        (SpeechEngineType(typeString: type) ?? .avSpeechSynthesizer).localizedName
    }

    static func restrictedSystemVoice(_ setting: RealmSpeakerSetting, allowsOptionalFeatures: Bool) -> AVSpeechSynthesisVoice? {
        guard !allowsOptionalFeatures, IrodoriConfiguration.isBufferedEngine(setting.type) else { return nil }
        return SystemVoiceSelection.voice(language: setting.locale) ?? SystemVoiceSelection.osFallback(language: setting.locale)
    }
    static func fold(_ value: String) -> String { value.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:Locale(identifier:"ja_JP")) }
    func matches(_ terms: [String]) -> Bool { let key=searchKey; return terms.allSatisfy { key.contains($0) } }
    static func precedes(_ a: Self, _ b: Self, standardID: String) -> Bool {
        if (a.id == standardID) != (b.id == standardID) { return a.id == standardID }
        let result=a.name.compare(b.name,options:[.numeric,.caseInsensitive,.widthInsensitive],locale:Locale(identifier:"ja_JP"))
        return result == .orderedSame ? a.id.utf8.lexicographicallyPrecedes(b.id.utf8) : result == .orderedAscending
    }
}

class SpeakerSettingsViewController: FormViewController, RealmObserverResetDelegate, UISearchResultsUpdating {
    let speaker = SpeechBlockSpeaker()
    var testText = NSLocalizedString("SpeakSettingsTableViewController_ReadTheSentenceForTest", comment: "ここに書いた文をテストで読み上げます。")
    static var isRateSettingSync = true
    var rateSyncValue:Float? = nil
    static var isVolumeSettingSync = true
    var volumeSyncValue:Float? = nil
    var hideCache:[String:Bool] = [:]
    var sliderMoveDate:Date = Date(timeIntervalSince1970: 0)
    
    var speakerSettingNotificationToken:NotificationToken? = nil
    private var voiceAssetNotificationToken: NotificationToken?
    private var refreshingSettingRows = false

    private struct VoiceInfo: Sendable { let identifier: String; let name: String; let language: String }
    private var voiceInventory: [VoiceInfo] = []
    private var voiceNamesByID: [String:String] = [:]
    private var voicevoxNames: [UInt32:String] = [:]
    private var metadataReady = false
    private var metadataTask: Task<Void,Never>?
    private var lastMetadataLoad = 0.0
    private var metadataReadySeconds = 0.0
    private var firstDisplaySeconds = 0.0
    private var summaries: [String:SpeakerSettingsSummary] = [:]
    private var summarySections: [String:Section] = [:]
    private var displayedSpeakerOrder: [String] = []
    private var expandedSpeakerIDs: Set<String> = []
    private var expandedAIProfiles=Set<String>()
    private var standardSpeakerID = ""
    var initialSpeakerID: String?
    private var pendingExpansion: String?
    private var pendingAddedScroll: String?
    private var peopleNotificationToken: NotificationToken?
    private var globalSpeakerNotificationToken: NotificationToken?
    private var editingSpeakerIDs = Set<String>()
    private lazy var speakerEditButton = UIBarButtonItem(barButtonSystemItem: .edit,
        target: self, action: #selector(beginSpeakerSettingsEditing))
    private lazy var speakerDoneButton = UIBarButtonItem(barButtonSystemItem: .done,
        target: self, action: #selector(endSpeakerSettingsEditing))
    private lazy var selectVisibleSpeakers = UIBarButtonItem(image: UIImage(systemName: "checkmark.circle"),
        style: .plain, target: self, action: #selector(selectVisibleSpeakerSettings))
    private lazy var removeSelectedSpeakers = UIBarButtonItem(image: UIImage(systemName: "trash"),
        style: .plain, target: self, action: #selector(confirmSelectedSpeakerSettingsRemoval))
    private let speakerSearch = UISearchController(searchResultsController:nil)
    private var speakerQuery = ""
    private var searchBeforeChild: String?
    private var inventoryWasOnMain = true
    private var refreshingSummary = false
    func updateSearchResults(for searchController: UISearchController) {
        if searchBeforeChild != nil, !searchController.isActive {return}
        let query = searchController.searchBar.text ?? ""
        if isEditing, speakerQuery != query { editingSpeakerIDs.removeAll() }
        speakerQuery = query
        applySpeakerFilter()
    }
    private func applySpeakerFilter() {
        let started=ProcessInfo.processInfo.systemUptime
        defer {profileSettings("queryFilter",since:started);publishSettingsProfile()}
        let compact=speakerSearch.isActive || !speakerQuery.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let terms=SpeakerSettingsSummary.fold(speakerQuery).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        UIView.performWithoutAnimation {
            for tag in ["SpeakerTestText","SpeakerRateSync","SpeakerVolumeSync"] {
                if let row=form.rowBy(tag:tag),row.isHidden != compact {row.hidden=Condition(booleanLiteral:compact);row.evaluateHidden()}
            }
            for (id,section) in summarySections {
                let visible=expandedSpeakerIDs.contains(id) || summaries[id]?.matches(terms) == true
                if section.isHidden == visible { section.hidden=Condition(booleanLiteral:!visible);section.evaluateHidden() }
            }
        }
        refreshSpeakerEditingControls()
    }
    private func editableSpeakerID(at path: IndexPath) -> String? {
        guard path.row == 0, path.section < form.count, let tag = form[path.section].tag,
              tag.hasPrefix("SpeakerSection-") else { return nil }
        let id = String(tag.dropFirst("SpeakerSection-".count))
        return id != standardSpeakerID && summaries[id] != nil ? id : nil
    }

    private func visibleEditableSpeakerPaths() -> [(IndexPath, String)] {
        (0..<form.count).compactMap { index in
            let path = IndexPath(row: 0, section: index)
            return editableSpeakerID(at: path).map { (path, $0) }
        }
    }

    override func setEditing(_ editing: Bool, animated: Bool) {
        super.setEditing(editing, animated: animated)
        guard isViewLoaded else { return }
        view.endEditing(true)
        editingSpeakerIDs.removeAll()
        if editing {
            // Detail controls should not be actionable while selecting settings for deletion.
            let expanded = expandedSpeakerIDs
            expandedSpeakerIDs.removeAll()
            pendingExpansion = nil
            UIView.performWithoutAnimation {
                for id in expanded {
                    guard let old = summarySections[id], let index = form.firstIndex(of: old) else { continue }
                    hideCache[id] = true
                    let section = collapsedSpeakerSection(id)
                    form[index] = section
                    summarySections[id] = section
                }
            }
        }
        tableView.setEditing(editing, animated: animated)
        navigationItem.rightBarButtonItems = editing ? [speakerDoneButton, removeSelectedSpeakers, selectVisibleSpeakers] : [speakerEditButton]
        applySpeakerFilter()
    }

    @objc private func beginSpeakerSettingsEditing() { setEditing(true, animated: true) }
    @objc private func endSpeakerSettingsEditing() { setEditing(false, animated: true) }

    private func refreshSpeakerEditingControls() {
        guard isEditing else { return }
        let editable = visibleEditableSpeakerPaths()
        editingSpeakerIDs.formIntersection(Set(editable.map { $0.1 }))
        for path in tableView.indexPathsForSelectedRows ?? [] {
            if editableSpeakerID(at: path).map({ editingSpeakerIDs.contains($0) }) != true {
                tableView.deselectRow(at: path, animated: false)
            }
        }
        for (path, id) in editable where editingSpeakerIDs.contains(id) {
            tableView.selectRow(at: path, animated: false, scrollPosition: .none)
        }
        selectVisibleSpeakers.isEnabled = editingSpeakerIDs.count < editable.count
        removeSelectedSpeakers.isEnabled = !editingSpeakerIDs.isEmpty
        removeSelectedSpeakers.accessibilityValue = String(editingSpeakerIDs.count)
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        isEditing ? editableSpeakerID(at: indexPath) != nil : super.tableView(tableView, canEditRowAt: indexPath)
    }

    override func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        if isEditing { return editableSpeakerID(at: indexPath) == nil ? nil : indexPath }
        return super.tableView(tableView, willSelectRowAt: indexPath)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard isEditing else { super.tableView(tableView, didSelectRowAt: indexPath); return }
        if let id = editableSpeakerID(at: indexPath) { editingSpeakerIDs.insert(id) }
        refreshSpeakerEditingControls()
    }

    func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
        guard isEditing else { return }
        if let id = editableSpeakerID(at: indexPath) { editingSpeakerIDs.remove(id) }
        refreshSpeakerEditingControls()
    }

    @objc private func selectVisibleSpeakerSettings() {
        editingSpeakerIDs = Set(visibleEditableSpeakerPaths().map { $0.1 })
        refreshSpeakerEditingControls()
    }

    @objc private func confirmSelectedSpeakerSettingsRemoval() {
        let selected = editingSpeakerIDs
        guard !selected.isEmpty else { return }
        let title = String(format: NSLocalizedString("SpeakerSettings_BulkDeleteConfirm", comment: ""), selected.count)
        let alert = UIAlertController(title: title, message: NSLocalizedString("SpeakerSettings_BulkDeleteHelp", comment: ""), preferredStyle: .alert)
        alert.addAction(.init(title: NSLocalizedString("Cancel_button", comment: ""), style: .cancel))
        alert.addAction(.init(title: NSLocalizedString("SpeakerSettings_BulkDelete", comment: ""), style: .destructive) { [weak self] _ in
            self?.removeSpeakerSettings(selected)
        })
        present(alert, animated: true)
    }

    private func removeSpeakerSettings(_ ids: Set<String>) {
        RealmUtil.RealmBlock { realm in
            RealmUtil.WriteWith(realm: realm, withoutNotifying: [speakerSettingNotificationToken]) { realm in
                guard let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID else { return }
                for id in ids where id != standardID {
                    RealmSpeakerSetting.SearchFromWith(realm: realm, name: id)?.delete(realm: realm)
                }
            }
        }
        editingSpeakerIDs.subtract(ids)
        refreshSpeakerSettingRows()
    }

    private func configureSummary(_ row: LabelRow, id: String) {
        guard let info=summaries[id] else { return }
        row.cellStyle = .subtitle
        row.title = info.title
        row.value = info.engine + NSLocalizedString("IrodoriL10n_Text_e002ca", value: " · ", comment: "Irodori and AI interface") + info.voice
        row.cellUpdate { [weak self] cell,_ in
            guard let self, let info=self.summaries[id] else { return }
            cell.textLabel?.numberOfLines=1;cell.detailTextLabel?.numberOfLines=2
            cell.accessoryView=UIImageView(image:UIImage(systemName:self.expandedSpeakerIDs.contains(id) ? "chevron.down" : "chevron.right"))
            cell.accessibilityIdentifier="SpeakerSummary-"+id
            cell.accessibilityLabel=info.accessibilityTitle
            cell.accessibilityValue=(self.expandedSpeakerIDs.contains(id) ? NSLocalizedString("IrodoriL10n_Hide_details", value: "Hide details", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Show_details", value: "Show details", comment: "Irodori and AI interface"))+" / "+info.engine+" / "+info.voice
            cell.height={64}
        }
    }
    private func collapsedSpeakerSection(_ id: String) -> Section {
        let section=Section();section.tag="SpeakerSection-"+id
        section <<< LabelRow("TitleLabelRow-"+id) { self.configureSummary($0,id:id) }
            .onCellSelection { [weak self] _,_ in self?.toggleSpeaker(id) }
        return section
    }
    private func toggleSpeaker(_ id: String) {
        guard summaries[id] != nil else { return }
        if !metadataReady { pendingExpansion=id;navigationItem.prompt=NSLocalizedString("IrodoriL10n_Preparing_voice_information", value: "Preparing voice information…", comment: "Irodori and AI interface");return }
        speakerSearch.searchBar.resignFirstResponder()
        view.window?.endEditing(true)
        let opening = !expandedSpeakerIDs.contains(id)
        if opening { expandedSpeakerIDs.insert(id);hideCache[id]=false } else { expandedSpeakerIDs.remove(id);hideCache[id]=true }
        guard let old=summarySections[id],let index=form.firstIndex(of:old) else { return }
        var next:Section?
        if opening { RealmUtil.RealmBlock { realm in
            if let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id) { next=self.createSpeakSettingRows(currentSetting:setting) }
        } } else { next=collapsedSpeakerSection(id) }
        guard let next else { return };next.tag="SpeakerSection-"+id
        UIView.performWithoutAnimation { form[index]=next;summarySections[id]=next }
        if !opening { refreshSpeakerSummaries();applySpeakerFilter() } else { applySpeakerFilter() }
        if pendingAddedScroll == id, let path=form.rowBy(tag:"TitleLabelRow-"+id)?.indexPath {
            pendingAddedScroll=nil
            DispatchQueue.main.async { self.tableView.scrollToRow(at:path,at:.top,animated:true) }
        }
    }
    private func refreshSpeakerSummaries() {
        guard !refreshingSummary else { return };refreshingSummary=true;defer {refreshingSummary=false}
        let start=ProcessInfo.processInfo.systemUptime
        for style in VoicevoxCore.cachedStyles { voicevoxNames[style.styleId]=style.speakerName+" - "+style.name }
        RealmUtil.RealmBlock { realm in
            standardSpeakerID=RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerID ?? ""
            var people:[String:[String]]=[:]
            #if !targetEnvironment(macCatalyst)
            for person in realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false") { people[person.speakerID,default:[]].append(person.name) }
            let assets=Dictionary(uniqueKeysWithValues:realm.objects(RealmIrodoriVoiceAsset.self).map { ($0.id,($0.displayName,$0.isDeleted)) })
            #endif
            var next:[String:SpeakerSettingsSummary]=[:]
            for setting in realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false") {
                let id=setting.name, identifier=setting.voiceIdentifier
                if let fallback = SpeakerSettingsSummary.restrictedSystemVoice(setting, allowsOptionalFeatures: StorefrontFeaturePolicy.allowsOptionalFeatures) {
                    next[id] = .init(setting:setting,standardID:standardSpeakerID,engine:SpeechEngineType.avSpeechSynthesizer.localizedName,voice:fallback.name,people:people[id] ?? [])
                    continue
                }
                let engine=SpeakerSettingsSummary.engineDisplayName(forStoredType: setting.type)
                var voice=NSLocalizedString("IrodoriL10n_Not_set", value: "Not set", comment: "Irodori and AI interface")
                switch setting.type {
                case "VOICEVOX":
                    if let style=UInt32(identifier) { voice=voicevoxNames[style] ?? (metadataReady ? NSLocalizedString("IrodoriL10n_Speaker_not_downloaded", value: "Speaker not downloaded", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Preparing_speaker_information", value: "Preparing speaker information", comment: "Irodori and AI interface")) }
                case "IRODORI":
                    #if !targetEnvironment(macCatalyst)
                    if IrodoriVoiceAssetStore.isUnselectedVoice(identifier) { voice=NSLocalizedString("IrodoriL10n_Voice_from_global_settings_no_individual_setting", value: "Voice from global settings (no individual setting)", comment: "Irodori and AI interface") }
                    else if let asset=assets[identifier] {voice=(asset.0.isEmpty ? NSLocalizedString("IrodoriL10n_Unnamed_voice", value: "Unnamed voice", comment: "Irodori and AI interface") : asset.0)+(asset.1 ? NSLocalizedString("IrodoriL10n_deleted", value: " (deleted)", comment: "Irodori and AI interface") : "")}
                    else {voice=NSLocalizedString("IrodoriL10n_Voice_not_downloaded", value: "Voice not downloaded", comment: "Irodori and AI interface")}
                    #endif
                default:
                    if let selected=voiceNamesByID[identifier] {voice=selected}
                    else if !identifier.isEmpty {voice=metadataReady ? NSLocalizedString("IrodoriL10n_Audio_not_downloaded", value: "Audio not downloaded", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Preparing_voice_information_43d205", value: "Preparing voice information", comment: "Irodori and AI interface")}
                }
                next[id]=SpeakerSettingsSummary(setting:setting,standardID:standardSpeakerID,engine:engine,voice:voice,people:people[id] ?? [])
            }
            summaries=next
        }
        profileSettings("summaryRealmSnapshot",since:start)
        for id in Array(summarySections.keys) where summaries[id] == nil {
            if let old=summarySections.removeValue(forKey:id) { form.removeAll(where:{$0 === old}) }
            expandedSpeakerIDs.remove(id);displayedSpeakerOrder.removeAll(where:{$0 == id})
        }
        let sorted=summaries.values.sorted { SpeakerSettingsSummary.precedes($0,$1,standardID:standardSpeakerID) }.map(\.id)
        let order=expandedSpeakerIDs.isEmpty ? sorted : displayedSpeakerOrder.filter { summaries[$0] != nil } + sorted.filter { !displayedSpeakerOrder.contains($0) }
        for id in order where summarySections[id] == nil {
            let section=collapsedSpeakerSection(id)
            let terms=SpeakerSettingsSummary.fold(speakerQuery).split(whereSeparator:{$0.isWhitespace}).map(String.init)
            section.hidden=Condition(booleanLiteral:summaries[id]?.matches(terms) != true)
            summarySections[id]=section;form.append(section)
        }
        if order != displayedSpeakerOrder {
            // Reorder only at a non-editing boundary. Existing summary rows are reused.
            if expandedSpeakerIDs.isEmpty, !displayedSpeakerOrder.isEmpty { UIView.performWithoutAnimation {
                form.removeAll(where:{$0.tag?.hasPrefix("SpeakerSection-") == true})
                for id in order { if let section=summarySections[id] {form.append(section)} }
            } }
            displayedSpeakerOrder=order
        }
        for id in order {
            if let row=form.rowBy(tag:"TitleLabelRow-"+id) as? LabelRow,let info=summaries[id] {
                row.title=info.title;row.value=info.engine+NSLocalizedString("IrodoriL10n_Text_e002ca", value: " · ", comment: "Irodori and AI interface")+info.voice
                if let path=row.indexPath,tableView.indexPathsForVisibleRows?.contains(path) == true {row.updateCell()}
            }
        }
        // External metadata changes do not remove matching rows above an active editor.
        // A user query change or closing the editor is the explicit filtering boundary.
        if expandedSpeakerIDs.isEmpty {applySpeakerFilter()}
    }
    private static func finishVoiceLibrarySearch(_ navigation: UINavigationController?, action: @escaping (UINavigationController) -> Void) {
        guard let navigation else { return }
        if let search = navigation.topViewController?.navigationItem.searchController, search.isActive {
            search.dismiss(animated: false) { [weak navigation, weak search] in
                guard let navigation else { return }; search?.isActive = false; action(navigation)
            }
        } else { action(navigation) }
    }
    private func pushSpeakerChild(_ controller: UIViewController) {
        if !speakerQuery.isEmpty { searchBeforeChild=speakerQuery }
        speakerSearch.searchBar.resignFirstResponder()
        // UISearchController dismissal owns a navigation transition. Push only after it ends.
        if speakerSearch.isActive {
            speakerSearch.dismiss(animated:false) { [weak self] in
                guard let self else {return}
                speakerSearch.isActive=false
                navigationController?.pushViewController(controller,animated:true)
            }
        } else { navigationController?.pushViewController(controller,animated:true) }
    }
    private func loadSpeakerMetadata(force: Bool = false) {
        guard metadataTask == nil, force || !metadataReady else { return }
        lastMetadataLoad=ProcessInfo.processInfo.systemUptime
        let installed=Dictionary(VoicevoxCore.cachedStyles.map { ($0.styleId,$0.speakerName+" - "+$0.name) },uniquingKeysWith:{$1})
        metadataTask=Task { [weak self] in
            let result=await Task.detached(priority:.userInitiated) { () -> ([VoiceInfo],[UInt32:String],Double,Double,Bool) in
                let start=ProcessInfo.processInfo.systemUptime
                let voices=AVSpeechSynthesisVoice.speechVoices().map { VoiceInfo(identifier:$0.identifier,name:$0.name,language:$0.language) }
                let voiceSeconds=ProcessInfo.processInfo.systemUptime-start
                let catalogueStart=ProcessInfo.processInfo.systemUptime
                var names:[UInt32:String]=[:]
                if let catalog=VoicevoxVoiceModelCatalogLoader.preferredCatalog() {
                    for file in catalog.voiceModels {for speaker in file.speakers {for style in speaker.styles {names[style.styleId]=speaker.name+" - "+style.name}}}
                }
                return (voices,names,voiceSeconds,ProcessInfo.processInfo.systemUptime-catalogueStart,Thread.isMainThread)
            }.value
            guard let self,!Task.isCancelled else {return}
            inventoryWasOnMain=result.4;voiceInventory=result.0;voiceNamesByID=Dictionary(result.0.map {($0.identifier,$0.name)},uniquingKeysWith:{$1});voicevoxNames=result.1.merging(installed,uniquingKeysWith:{$1});metadataReady=true
            settingsProfile["systemVoiceInventory",default:0] += result.2;settingsProfileCounts["systemVoiceInventory",default:0] += 1
            settingsProfile["voicevoxCatalogBackground",default:0] += result.3;settingsProfileCounts["voicevoxCatalogBackground",default:0] += 1
            navigationItem.prompt=nil
            refreshSpeakerSettingRows();metadataReadySeconds=ProcessInfo.processInfo.systemUptime-settingsProfileStarted
            metadataTask=nil;publishSettingsProfile()
            if let id=pendingExpansion {pendingExpansion=nil;toggleSpeaker(id)}
        }
    }

    private var settingsProfileStarted = 0.0
    private var settingsProfile: [String: Double] = [:]
    private var settingsProfileCounts: [String: Int] = [:]
    private var profilingSettings: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return IrodoriConfiguration.isRegistrationUITesting && ProcessInfo.processInfo.arguments.contains("-SpeakerSettingsPerformanceTesting")
        #else
        return false
        #endif
    }
    private func profileSettings(_ key: String, since start: Double) {
        guard profilingSettings else { return }
        settingsProfile[key,default:0] += ProcessInfo.processInfo.systemUptime - start
        settingsProfileCounts[key,default:0] += 1
    }
    private func settingsSystemVoices() -> [VoiceInfo] { voiceInventory }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if firstDisplaySeconds == 0 {firstDisplaySeconds=ProcessInfo.processInfo.systemUptime-settingsProfileStarted}
        publishSettingsProfile()
        restoreSpeakerScrollOffset()
    }
    private func publishSettingsProfile() {
        guard profilingSettings, firstDisplaySeconds > 0 else { return }
        let payload:[String:Any] = ["phase":"optimized","screenSeconds":firstDisplaySeconds,"metadataReadySeconds":metadataReadySeconds,"searchReady":metadataReady && metadataReadySeconds > 0,
            "componentsInclusiveSeconds":settingsProfile,"calls":settingsProfileCounts,"settings":summaries.count,"formRows":form.rows.count,"allConstructedRows":form.allRows.count,"expanded":expandedSpeakerIDs.count,"mainThread":Thread.isMainThread,"inventoryOnBackground":!inventoryWasOnMain,"cachedVoicevoxStyles":VoicevoxCore.cachedStyles.count,"nativeSetupSkipped":true,"fixture":"mixed system/VOICEVOX/Irodori; synthetic voice assets; no real user DB"]
        guard let bytes=try? JSONSerialization.data(withJSONObject:payload,options:[.sortedKeys]),let value=String(data:bytes,encoding:.utf8) else {return}
        let label=UILabel();label.text=NSLocalizedString("IrodoriL10n_Speech_settings", value: "Speech settings", comment: "Irodori and AI interface");label.font = .preferredFont(forTextStyle:.headline);label.isAccessibilityElement=true
        label.accessibilityIdentifier="SpeakerSettingsProfile";label.accessibilityValue=value;navigationItem.titleView=label
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        settingsProfileStarted = ProcessInfo.processInfo.systemUptime

        // Do any additional setup after loading the view.
        BehaviorLogger.AddLog(description: "SettingsViewController viewDidLoad", data: [:])
        self.title = NSLocalizedString("SpeakerSettingsViewController_TitleText", comment: "話者設定")
        createSettingsTable()
        registNotificationCenter()
        NotificationCenter.default.addObserver(self, selector: #selector(storefrontDidChange), name: StorefrontFeaturePolicy.changed, object: nil)
        registNotificationToken()
        RealmObserverHandler.shared.AddDelegate(delegate: self)
        speakerSearch.obscuresBackgroundDuringPresentation=false;speakerSearch.hidesNavigationBarDuringPresentation=false
        speakerSearch.searchResultsUpdater=self;speakerSearch.searchBar.placeholder=NSLocalizedString("IrodoriL10n_Setting_voice_speaker_or_character_name", value: "Setting, voice, speaker, or character name", comment: "Irodori and AI interface")
        speakerSearch.searchBar.searchTextField.accessibilityIdentifier="SpeakerSettingsSearch"
        navigationItem.searchController=speakerSearch;navigationItem.hidesSearchBarWhenScrolling=false;definesPresentationContext=true
        tableView.allowsMultipleSelectionDuringEditing = true
        speakerEditButton.accessibilityIdentifier = "SpeakerSettingsEdit"
        speakerDoneButton.accessibilityIdentifier = "SpeakerSettingsDone"
        selectVisibleSpeakers.accessibilityIdentifier = "SpeakerSettingsSelectVisible"
        selectVisibleSpeakers.accessibilityLabel = NSLocalizedString("SpeakerSettings_SelectVisible", comment: "")
        removeSelectedSpeakers.accessibilityIdentifier = "SpeakerSettingsDeleteSelected"
        removeSelectedSpeakers.accessibilityLabel = NSLocalizedString("SpeakerSettings_BulkDelete", comment: "")
        if navigationItem.rightBarButtonItems?.isEmpty ?? true {
            navigationItem.rightBarButtonItem = speakerEditButton
        }
        if let id = initialSpeakerID { pendingExpansion = id; pendingAddedScroll = id }
        loadSpeakerMetadata()
        if StorefrontFeaturePolicy.allowsOptionalFeatures && VoicevoxCore.isAvailableOnThisOS && !IrodoriConfiguration.isRegistrationUITesting {
            Task { [weak self] in
                let paths=await Task.detached(priority:.utility) { VoicevoxCore.currentVoiceModelFilePaths() }.value
                try? await VoicevoxCore.shared.reloadStyleCatalog(voiceModelFilePaths:paths)
                guard let self else {return}
                let installed=Dictionary(VoicevoxCore.cachedStyles.map {($0.styleId,$0.speakerName+" - "+$0.name)},uniquingKeysWith:{$1})
                self.voicevoxNames.merge(installed,uniquingKeysWith:{$1});self.refreshSpeakerSettingRows()
            }
        }
    }

    private var savedSpeakerScrollOffset: CGPoint?
    private var savedSpeakerScrollAnchor: (IndexPath, CGFloat)?
    override func viewWillDisappear(_ animated: Bool) {
        savedSpeakerScrollOffset = tableView.contentOffset
        let visible = tableView.indexPathsForVisibleRows ?? []
        if let index = visible.first(where: { tableView.cellForRow(at: $0)?.accessibilityIdentifier?.hasPrefix("IrodoriFallbackEntry-") == true }) ?? visible.first {
            savedSpeakerScrollAnchor = (index, tableView.rectForRow(at: index).minY - tableView.contentOffset.y)
        }
        super.viewWillDisappear(animated)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if let query=searchBeforeChild {speakerQuery=query;speakerSearch.searchBar.text=query;searchBeforeChild=nil}
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            refreshSpeakerSettingRows()
            for id in expandedAIProfiles {refreshAIProfileRows(id)}
            tableView.endUpdates()
        }
    }

    @objc private func storefrontDidChange() {
        form.rowBy(tag:"AIVoiceCandidateEntry")?.evaluateHidden()
        refreshSpeakerSettingRows()
    }

    private func restoreSpeakerScrollOffset() {
        guard let offset = savedSpeakerScrollOffset else { return }
        savedSpeakerScrollOffset = nil
        tableView.layoutIfNeeded()
        let targetY: CGFloat
        if let (index, relativeY) = savedSpeakerScrollAnchor, index.section < tableView.numberOfSections, index.row < tableView.numberOfRows(inSection: index.section) {
            targetY = tableView.rectForRow(at: index).minY - relativeY
        } else { targetY = offset.y }
        savedSpeakerScrollAnchor = nil
        let minimum = -tableView.adjustedContentInset.top
        let maximum = max(minimum, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        tableView.setContentOffset(CGPoint(x: offset.x, y: max(minimum, min(targetY, maximum))), animated: false)
    }

    /// 今この端末で使えるスタイルの styleId 一覧。
    static func availableVoicevoxStyleIds() -> Set<UInt32> {
        return Set(VoicevoxCore.cachedStyles.map { $0.styleId })
    }

    /// 今この話者設定が指している styleId。取得済みでなくても返す。
    static func currentVoicevoxStyleId(targetID: String) -> UInt32? {
        return RealmUtil.RealmBlock { (realm) -> UInt32? in
            guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID),
                  setting.type == "VOICEVOX" else { return nil }
            return UInt32(setting.voiceIdentifier)
        }
    }

    /// 未取得のスタイルの名前。手元に無いので、カタログから引く。
    /// これが無いと「(未取得) スタイル番号 37」としか出せず、
    /// 誰を選んでいたのか利用者に分からない。
    static func catalogStyleLabel(for styleId: UInt32) -> String? {
        guard let catalog = VoicevoxVoiceModelCatalogLoader.preferredCatalog(),
              let entry = catalog.entry(forStyleId: styleId) else { return nil }
        return entry.displayName
    }

    /// VOICEVOX話者設定の voiceIdentifier を見て、スタイル選択行に表示すべきラベルを返す。
    ///
    /// **未取得なだけの設定は書き換えない。** 音声モデルを消しただけで
    /// 全ての小説の話者設定が別人に書き換わり、取り直しても戻らない、という
    /// 取り返しのつかない壊れ方をするため(詳細は VoicevoxStyleSelection.swift)。
    ///
    /// 書き換えるのは「styleId ですらない」場合だけ。これは読み上げエンジンを
    /// AVSpeechSynthesizer から VOICEVOX に切り替えた時、従来 setting.type しか
    /// 書いていなかったために voiceIdentifier が AVSpeech の音声ID
    /// (例: com.apple.ttsbundle.siri_O-ren_ja-JP_premium)のまま残る、という残骸で、
    /// 放っておくと再生側が styleId=0 にフォールバックして意図しない話者で読み上げ、
    /// 先行合成との間でキーが食い違って地の文が常に無音になる原因にもなる。
    @discardableResult
    private func resolveVoicevoxStyleLabel(targetID: String) -> String? {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return nil }
        let profileStart = ProcessInfo.processInfo.systemUptime
        defer { profileSettings("voicevoxLabel",since:profileStart) }
        let availableStyleIds = SpeakerSettingsViewController.availableVoicevoxStyleIds()
        var resultLabel: String? = nil
        RealmUtil.RealmBlock { (realm) -> Void in
            guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) else { return }
            let selection = VoicevoxStyleSelectionResolver.resolve(
                voiceIdentifier: setting.voiceIdentifier, availableStyleIds: availableStyleIds)
            switch selection {
            case .available(let styleId):
                resultLabel = SpeakerSettingsViewController.voicevoxStyleLabel(for: styleId)
            case .notDownloaded(let styleId):
                // 保存値には触らない。音声モデルを取り直せば、そのまま元の話者に戻る。
                resultLabel = VoicevoxStyleSelectionResolver.notDownloadedLabel(
                    styleId: styleId,
                    knownName: SpeakerSettingsViewController.voicevoxStyleLabel(for: styleId)
                        ?? self.voicevoxNames[styleId])
            case .notAStyleId:
                // ★VOICEVOX を使う話者設定でない限り、絶対に書き換えない。
                // AVSpeechSynthesizer の話者設定の voiceIdentifier は音声IDそのものなので、
                // ここで styleId を書き込むと、選んであった音声が失われる。
                guard setting.type == "VOICEVOX" else { return }
                guard let fallbackLabel = SpeakerSettingsViewController.voicevoxStyleOptionLabels().first,
                      let fallbackStyleId = SpeakerSettingsViewController.voicevoxStyleId(forLabel: fallbackLabel) else {
                    // 音声モデルを1つも持っていない時は直しようが無いので、何もしない。
                    // (下手に既定値を書くより、未設定のままにしておく方が害が無い)
                    return
                }
                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                    setting.voiceIdentifier = String(fallbackStyleId)
                }
                resultLabel = fallbackLabel
            }
        }
        return resultLabel
    }

    // 画面上の全VOICEVOXスタイル選択行の表示を最新化する。
    // (音声モデルを取得すると「(未取得) …」だった行が本来の名前に変わる)
    func refreshAllVoicevoxStyleRows() {
        for row in self.form.rows.compactMap({ $0 as? LabelRow }) where row.tag?.hasPrefix("VoicevoxStyleRow-") == true {
            let targetID = String(row.tag?.dropFirst("VoicevoxStyleRow-".count) ?? "")
            row.value = self.resolveVoicevoxStyleLabel(targetID: targetID) ?? row.value
            row.updateCell()
        }
    }

    static func voicevoxStyleOptionLabels() -> [String] {
        return VoicevoxCore.cachedStyles.map { style in
            "\(style.speakerName) - \(style.name)"
        }
    }
    static func voicevoxStyleLabel(for styleId: UInt32) -> String? {
        guard let style = VoicevoxCore.cachedStyles.first(where: { $0.styleId == styleId }) else { return nil }
        return "\(style.speakerName) - \(style.name)"
    }
    static func voicevoxStyleId(forLabel label: String) -> UInt32? {
        return VoicevoxCore.cachedStyles.first(where: { "\($0.speakerName) - \($0.name)" == label })?.styleId
    }
    deinit {
        RealmObserverHandler.shared.RemoveDelegate(delegate: self)
        self.unregistNotificationCenter()
    }
    
    func StopObservers() {
        speakerSettingNotificationToken = nil
        voiceAssetNotificationToken = nil
        peopleNotificationToken=nil;globalSpeakerNotificationToken=nil
    }
    func RestartObservers() {
        registNotificationToken()
    }
    
    func registNotificationToken() {
        NiftyUtility.DispatchSyncMainQueue {
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let speakerSettings = RealmSpeakerSetting.GetAllObjectsWith(realm: realm) else { return }
                self.speakerSettingNotificationToken = speakerSettings.observe({ (change) in
                    switch change {
                    case .update(_, deletions: _, insertions: _, modifications: _):
                        DispatchQueue.main.async { [weak self] in self?.refreshSpeakerSettingRows() }
                    case .initial(_):
                        break
                    default:
                        break
                    }
                })
                #if !targetEnvironment(macCatalyst)
                self.voiceAssetNotificationToken = realm.objects(RealmIrodoriVoiceAsset.self).observe { [weak self] change in
                    guard case .update = change else { return }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.refreshSpeakerSettingRows()
                    }
                }
                self.peopleNotificationToken=realm.objects(RealmManualDialoguePerson.self).observe { [weak self] change in
                    guard case .update = change else {return};DispatchQueue.main.async {self?.refreshSpeakerSummaries()}
                }
                #endif
                self.globalSpeakerNotificationToken=RealmGlobalState.GetInstanceWith(realm:realm)?.observe { [weak self] change in
                    guard case .change(_,let properties)=change,properties.contains(where:{$0.name == "defaultSpeakerID"}) else {return}
                    DispatchQueue.main.async {self?.refreshSpeakerSettingRows()}
                }
            }
        }
    }

    // Value changes keep the existing Eureka row objects, editing state and table position.
    // Only adding/removing a speaker changes the section structure.
    func refreshSpeakerSettingRows() {
        refreshSpeakerSummaries()
        refreshExpandedSpeakerRows()
    }
    private func refreshExpandedSpeakerRows() {
        RealmUtil.RealmBlock { realm in
            guard let settings = RealmSpeakerSetting.GetAllObjectsWith(realm: realm) else { return }
            self.refreshingSettingRows = true
            defer { self.refreshingSettingRows = false }
            func stringRow(_ tag: String, value: String, options: [String]? = nil, readOnly: Bool = false) {
                #if targetEnvironment(macCatalyst)
                guard let row = self.form.rowBy(tag: tag) as? PushRow<String> else { return }
                #else
                guard let row = self.form.rowBy(tag: tag) as? AlertRow<String> else { return }
                #endif
                if let options { row.options = options }
                row.disabled = Condition(booleanLiteral: readOnly)
                row.evaluateDisabled()
                if row.value != value { row.value = value; row.updateCell() }
            }
            let languages = Set(settingsSystemVoices().map(\.language))
            for setting in settings where self.expandedSpeakerIDs.contains(setting.name) {
                let id = setting.name
                for (tag, value) in [("PitchSliderRow-",setting.pitch),("RateSliderRow-",setting.rate),("VolumeSliderRow-",setting.volume)] {
                    if let row = self.form.rowBy(tag:tag + id) as? SliderRow, row.value != value {
                        if tag == "RateSliderRow-" { self.rateSyncValue = nil }
                        if tag == "VolumeSliderRow-" { self.volumeSyncValue = nil }
                        row.value = value; row.updateCell()
                    }
                }
                let fallback = SpeakerSettingsSummary.restrictedSystemVoice(setting, allowsOptionalFeatures: StorefrontFeaturePolicy.allowsOptionalFeatures)
                let language = fallback?.language ?? (IrodoriConfiguration.isBufferedEngine(setting.type) ? "ja-JP" : setting.locale)
                let engines = SpeechLanguageEngineCatalog.engines(language:language,systemLanguages:languages,voicevox:VoicevoxCore.isAvailableOnThisOS,irodori:IrodoriConfiguration.supported).compactMap { $0.typeString }
                stringRow("LanguageAlertRow-" + id,value:language,readOnly:fallback != nil)
                let engine = fallback == nil ? setting.type : "AVSpeechSynthesizer"
                stringRow("EngineTypeAlertRow-" + id,value:engine,options:engines,readOnly:fallback != nil)
                if let fallback {
                    stringRow("VoiceIdentifierAlertRow-" + id,value:fallback.name,options:[fallback.name],readOnly:true)
                } else {
                    let voices = self.settingsSystemVoices().filter { $0.language == setting.locale }
                    let name = SystemVoiceSelection.voice(preferredIdentifier:setting.voiceIdentifier,language:setting.locale)?.name ?? ""
                    stringRow("VoiceIdentifierAlertRow-" + id,value:name,options:voices.map(\.name))
                }
                if setting.type == "VOICEVOX", let row = self.form.rowBy(tag:"VoicevoxStyleRow-" + id) as? LabelRow {
                    let value = self.resolveVoicevoxStyleLabel(targetID:id)
                    if row.value != value { row.value = value; row.updateCell() }
                }
                self.form.rowBy(tag:"IrodoriVoiceRow-" + id)?.updateCell()
                self.form.rowBy(tag:"IrodoriFallbackRow-" + id)?.updateCell()
                for prefix in ["LanguageAlertRow-","EngineTypeAlertRow-","VoiceIdentifierAlertRow-","VoicevoxStyleRow-","IrodoriVoiceRow-","IrodoriFallbackRow-","RemoveButtonRow-","RenameSpeaker-"] { self.form.rowBy(tag:prefix + id)?.evaluateHidden() }
            }
        }
    }
    
    func registNotificationCenter() {
        NovelSpeakerNotificationTool.addObserver(selfObject:ObjectIdentifier(self),name:UIApplication.didBecomeActiveNotification,queue:.main) { [weak self] _ in
            guard let self,ProcessInfo.processInfo.systemUptime-self.lastMetadataLoad > 5 else {return}
            self.loadSpeakerMetadata(force:true)
        }
        NovelSpeakerNotificationTool.addObserver(selfObject: ObjectIdentifier(self), name: Notification.Name.NovelSpeaker.RealmSettingChanged, queue: .main) { (notification) in
            DispatchQueue.main.async {
                self.navigationController?.popViewController(animated: true)
            }
        }
    }
    func unregistNotificationCenter() {
        NovelSpeakerNotificationTool.removeObserver(selfObject: ObjectIdentifier(self))
    }
    
    func testSpeech(pitch:Float, rate: Float, volume: Float, identifier: String, locale: String, type: String, text: String, fallbackVoiceIdentifier: String = "") {
        // Native preparation belongs to the synthesis engine lease. Start immediately so
        // a new preview cancels its predecessor instead of queueing uncancellable setup tasks.
        performTestSpeech(pitch:pitch,rate:rate,volume:volume,identifier:identifier,locale:locale,type:type,text:text,fallbackVoiceIdentifier:fallbackVoiceIdentifier)
    }
    private func performTestSpeech(pitch:Float,rate:Float,volume:Float,identifier:String,locale:String,type:String,text:String,fallbackVoiceIdentifier:String = "") {
        let speakerSetting = RealmSpeakerSetting()
        speakerSetting.pitch = pitch
        speakerSetting.rate = rate
        speakerSetting.volume = volume
        speakerSetting.voiceIdentifier = identifier
        speakerSetting.locale = locale
        speakerSetting.type = type
        speakerSetting.irodoriFallbackVoiceIdentifier = fallbackVoiceIdentifier
        let defaultSpeaker = SpeakerSetting(from: speakerSetting)
        speaker.StopSpeech()
        speaker.SetText(content: text, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max, defaultSpeaker: defaultSpeaker, sectionConfigList: [], waitConfigList: [], sortedSpeechModArray: [])
        speaker.StartSpeech()
    }
    
    func currentEngineType(targetID: String) -> String {
        let fallback = SpeechEngineType.avSpeechSynthesizer.typeString ?? ""
        #if targetEnvironment(macCatalyst)
        if let row = self.form.rowBy(tag: "EngineTypeAlertRow-\(targetID)") as? PushRow<String> {
            return row.value ?? fallback
        }
        #else
        if let row = self.form.rowBy(tag: "EngineTypeAlertRow-\(targetID)") as? AlertRow<String> {
            return row.value ?? fallback
        }
        #endif
        return fallback
    }

    func createSpeakSettingRows(currentSetting:RealmSpeakerSetting) -> Section {
        let profileStart = ProcessInfo.processInfo.systemUptime
        defer { profileSettings("detailRowsInclusive",since:profileStart) }
        let targetID = currentSetting.name
        var isDefaultSpeakerSetting = false
        let realmStart = ProcessInfo.processInfo.systemUptime
        RealmUtil.RealmBlock { (realm) -> Void in
            if let globalState = RealmGlobalState.GetInstanceWith(realm: realm) {
                if let defaultSpeakerSetting = globalState.defaultSpeakerWith(realm: realm) {
                    if defaultSpeakerSetting.name == targetID {
                        isDefaultSpeakerSetting = true
                    }
                }
            }
        }

        profileSettings("defaultSpeakerRealmLookup",since:realmStart)
        let section = Section()
        section <<< LabelRow("TitleLabelRow-"+targetID) { self.configureSummary($0,id:targetID) }
            .onCellSelection { [weak self] _,_ in self?.toggleSpeaker(targetID) }
        section
        <<< ButtonRow("RenameSpeaker-\(targetID)") {
            $0.title=NSLocalizedString("IrodoriL10n_Change_display_name", value: "Change display name", comment: "Irodori and AI interface")
            $0.cell.accessibilityIdentifier="RenameSpeaker-"+targetID
            $0.hidden=Condition.function(["TitleLabelRow-"+targetID],{_ in
                RealmUtil.RealmBlock {realm in RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerID == targetID}
            })
        }.onCellSelection { [weak self] _,_ in
            guard let self else {return}
            let title=RealmUtil.RealmBlock {realm in RealmSpeakerSetting.SearchFromWith(realm:realm,name:targetID)?.displayTitle ?? ""}
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogTextInput2Button(viewController:self,title:NSLocalizedString("IrodoriL10n_Speech_setting_display_name", value: "Speech setting display name", comment: "Irodori and AI interface"),message:nil,textFieldText:title,placeHolder:NSLocalizedString("IrodoriL10n_Display_name", value: "Display name", comment: "Irodori and AI interface"),leftButtonText:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),rightButtonText:NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface"),leftButtonAction:nil,rightButtonAction:{ text in
                    RealmUtil.RealmBlock {realm in
                        do {try RealmSpeakerSetting.rename(realm:realm,id:targetID,displayName:text);self.refreshSpeakerSettingRows()}
                        catch {DispatchQueue.main.async {NiftyUtility.EasyDialogOneButton(viewController:self,title:error.localizedDescription,message:nil,buttonTitle:nil,buttonAction:nil)}}
                    }
                },shouldReturnIsRightButtonClicked:true)
            }
        }
        <<< SliderRow("PitchSliderRow-\(targetID)") {
            $0.value = currentSetting.pitch
            $0.cell.slider.minimumValue = 0.5
            $0.cell.slider.maximumValue = 2.0
            $0.shouldHideValue = false
            $0.displayValueFor = { (value:Float?) -> String? in
                guard let value = value else { return "" }
                return String(format: "%.2f", value)
            }
            $0.steps = 2501
            $0.title = NSLocalizedString("SpeakSettingsViewController_PitchTitle", comment: "高さ")
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { (form) -> Bool in
                return self.hideCache[targetID] ?? false
            })
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            self.sliderMoveDate = Date()
            if let value = row.value {
                DispatchQueue.main.async {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                            RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                                setting.pitch = value
                            }
                        }
                    }
                }
            }
        })
        <<< SliderRow("RateSliderRow-\(targetID)") {
            $0.value = currentSetting.rate
            $0.cell.slider.minimumValue = AVSpeechUtteranceMinimumSpeechRate
            $0.cell.slider.maximumValue = AVSpeechUtteranceMaximumSpeechRate
            $0.shouldHideValue = false
            $0.displayValueFor = { (value:Float?) -> String? in
                guard let value = value else { return "" }
                return String(format: "%.2f", value)
            }
            $0.steps = 1001
            $0.title = NSLocalizedString("SpeakSettingsViewController_RateTitle", comment: "速度")
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { (form) -> Bool in
                return self.hideCache[targetID] ?? false
            })
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            self.sliderMoveDate = Date()
            guard let rate = row.value else{
                return
            }
            let currentRowTag = row.tag
            if SpeakerSettingsViewController.isRateSettingSync {
                if let syncValue = self.rateSyncValue, syncValue == rate { return }
                self.rateSyncValue = rate
                for row in self.form.rows.filter({ (row) -> Bool in
                    guard let row = row as? SliderRow else {
                        return false
                    }
                    guard let tag = row.tag else {
                        return false
                    }
                    return tag.hasPrefix("RateSliderRow-")
                }) {
                    guard let targetRow = row as? SliderRow else {
                        continue
                    }
                    guard let targetTag = targetRow.tag else {
                        continue
                    }
                    let targetID = String(targetTag.suffix(targetTag.count - 14))
                    DispatchQueue.main.async {
                        RealmUtil.RealmBlock { (realm) -> Void in
                            if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                                    setting.rate = rate
                                }
                            }
                        }
                    }
                    if let thisRowTag = row.tag, let currentRowTag = currentRowTag, thisRowTag == currentRowTag { continue }
                    targetRow.value = rate
                    targetRow.updateCell()
                }
            }else{
                DispatchQueue.main.async {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                            RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                                setting.rate = rate
                            }
                        }
                    }
                }
            }
        })
        section
        <<< SliderRow("VolumeSliderRow-\(targetID)") {
            $0.value = currentSetting.volume
            $0.cell.slider.minimumValue = 0.0
            $0.cell.slider.maximumValue = 1.0
            $0.shouldHideValue = false
            $0.displayValueFor = { (value:Float?) -> String? in
                guard let value = value else { return "" }
                return String(format: "%.2f", value)
            }
            $0.steps = 1000
            $0.title = NSLocalizedString("SpeakSettingsViewController_VolumeTitle", comment: "大きさ")
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { (form) -> Bool in
                return self.hideCache[targetID] ?? false
            })
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            self.sliderMoveDate = Date()
            guard let volume = row.value else{
                return
            }
            let currentRowTag = row.tag
            if SpeakerSettingsViewController.isVolumeSettingSync {
                if let volumeValue = self.volumeSyncValue, volumeValue == volume { return }
                self.volumeSyncValue = volume
                for row in self.form.rows.filter({ (row) -> Bool in
                    guard let row = row as? SliderRow else {
                        return false
                    }
                    guard let tag = row.tag else {
                        return false
                    }
                    return tag.hasPrefix("VolumeSliderRow-")
                }) {
                    guard let targetRow = row as? SliderRow else {
                        continue
                    }
                    guard let targetTag = targetRow.tag else {
                        continue
                    }
                    let targetID = String(targetTag.suffix(targetTag.count - 16))
                    DispatchQueue.main.async {
                        RealmUtil.RealmBlock { (realm) -> Void in
                            if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                                    setting.volume = volume
                                }
                            }
                        }
                    }
                    if let thisRowTag = row.tag, let currentRowTag = currentRowTag, thisRowTag == currentRowTag { continue }
                    targetRow.value = volume
                    targetRow.updateCell()
                }
            }else{
                DispatchQueue.main.async {
                    RealmUtil.RealmBlock { (realm) -> Void in
                        if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                            RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                                setting.volume = volume
                            }
                        }
                    }
                }
            }
        })
        #if targetEnvironment(macCatalyst)
        let engineTypeRow = PushRow<String>("EngineTypeAlertRow-\(targetID)")
        ConfigureCatalystSingleSelectionPushRow(engineTypeRow)
        #else
        let engineTypeRow = AlertRow<String>("EngineTypeAlertRow-\(targetID)")
        engineTypeRow.cancelTitle = NSLocalizedString("Cancel_button", comment: "Cancel")
        #endif
        engineTypeRow.cellUpdate { cell, _ in cell.accessibilityIdentifier = "SpeechEngine-" + targetID }
        engineTypeRow.title = NSLocalizedString("SpeakSettingsViewController_EngineTypeTitle", comment: "読み上げエンジン")
        engineTypeRow.selectorTitle = NSLocalizedString("SpeakSettingsViewController_EngineTypeDialogTitle", comment: "読み上げエンジンを選択してください")
        // ★画面に出す名前は SpeechEngineType.localizedName から取る。
        // 保存する値(Realm の type)とは別物なので、直に並べない事。
        // 以前はここに "AVSpeechSynthesizer" と直書きしていたため、
        // 読み替え辞書の対象エンジン選択(そちらは localizedName を使っている)と
        // 同じ選択肢が別の文字で出ていた。
        let systemLanguages = Set(settingsSystemVoices().map { $0.language })
        let restrictedVoice = SpeakerSettingsSummary.restrictedSystemVoice(currentSetting, allowsOptionalFeatures: StorefrontFeaturePolicy.allowsOptionalFeatures)
        let initialLanguage = restrictedVoice?.language ?? (IrodoriConfiguration.isBufferedEngine(currentSetting.type) ? "ja-JP" : currentSetting.locale)
        engineTypeRow.disabled = Condition(booleanLiteral: restrictedVoice != nil)
        let engineTypeOptions = SpeechLanguageEngineCatalog.engines(language: initialLanguage, systemLanguages: systemLanguages,
            voicevox: VoicevoxCore.isAvailableOnThisOS, irodori: IrodoriConfiguration.supported).compactMap { $0.typeString }
        engineTypeRow.options = engineTypeOptions
        engineTypeRow.displayValueFor = { typeString in
            guard let typeString = typeString else { return nil }
            return SpeechEngineType(typeString: typeString)?.localizedName ?? typeString
        }
        engineTypeRow.value = engineTypeOptions.contains(currentSetting.type) ? currentSetting.type : SpeechEngineType.avSpeechSynthesizer.typeString
        #if !targetEnvironment(macCatalyst)
        // 「システムの音声」だけでは AVSpeechSynthesizer の事だと分からないので、
        // 選ぶ場所で一度だけ添えておく(行の値としては出さない。VOICEVOX と字数が揃わなくなるため)。
        engineTypeRow.onPresent({ (_, selector) in
            selector.message = NSLocalizedString("SpeakSettingsViewController_EngineTypeDialogMessage", comment: "「システムの音声」は、OSが用意している読み上げ機能(AVSpeechSynthesizer)です。")
        })
        #endif
        engineTypeRow.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { _ in
            !SpeechLanguageEngineCatalog.offersGeneratedAudioSettings() || (self.hideCache[targetID] ?? false)
        })
        engineTypeRow.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            guard let type = row.value else { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID),
                      StorefrontFeaturePolicy.allowsOptionalFeatures ||
                      (type == "AVSpeechSynthesizer" && setting.type == "AVSpeechSynthesizer") else { return }
                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                    let oldType = setting.type
                    setting.type = type
                    #if targetEnvironment(macCatalyst)
                    let language = (self.form.rowBy(tag: "LanguageAlertRow-\(targetID)") as? PushRow<String>)?.value ?? initialLanguage
                    #else
                    let language = (self.form.rowBy(tag: "LanguageAlertRow-\(targetID)") as? AlertRow<String>)?.value ?? initialLanguage
                    #endif
                    setting.locale = language
                    if type == "IRODORI", oldType != type { setting.voiceIdentifier = IrodoriVoiceAssetStore.defaultVoiceIdentifier }
                    if type == "AVSpeechSynthesizer", oldType != type {
                        setting.voiceIdentifier = SystemVoiceSelection.voice(language: language)?.identifier ?? ""
                    }
                }
            }
            if type == "VOICEVOX" {
                // 従来はここで type しか書いていなかったため、voiceIdentifier が
                // AVSpeech の音声IDのまま残り、再生時に styleId=0 へフォールバックしていた。
                // 有効な styleId を確定させ、スタイル選択行の表示とも一致させる。
                if let label = self.resolveVoicevoxStyleLabel(targetID: targetID),
                   let styleRow = self.form.rowBy(tag: "VoicevoxStyleRow-\(targetID)") as? LabelRow {
                    styleRow.value = label
                }
            }
            for tag in ["LanguageAlertRow-\(targetID)", "VoiceIdentifierAlertRow-\(targetID)", "VoicevoxStyleRow-\(targetID)", "IrodoriVoiceRow-\(targetID)", "IrodoriFallbackRow-\(targetID)"] {
                if let row = self.form.rowBy(tag: tag) {
                    row.evaluateHidden()
                    row.updateCell()
                }
            }
        })

        #if targetEnvironment(macCatalyst)
        let languageRow = PushRow<String>("LanguageAlertRow-\(targetID)")
        ConfigureCatalystSingleSelectionPushRow(languageRow)
        #else
        let languageRow = AlertRow<String>("LanguageAlertRow-\(targetID)")
        languageRow.cancelTitle = NSLocalizedString("Cancel_button", comment: "Cancel")
        #endif
        languageRow.cellUpdate { cell, _ in cell.accessibilityIdentifier = "SpeechLanguage-" + targetID }
        languageRow.title = NSLocalizedString("SpeakSettingsViewController_LangageTitle", comment: "言語")
        languageRow.displayValueFor = { code in
            guard let code else { return nil }; return (Locale.current.localizedString(forIdentifier: code) ?? code) + " (" + code + ")"
        }
        languageRow.selectorTitle = NSLocalizedString("SpeakSettingsViewController_LanguageDialogTitle", comment: "言語を選択してください")
        let languageCodeArray = Array(systemLanguages.union(["ja-JP"])).sorted()
        languageRow.options = languageCodeArray
        languageRow.disabled = Condition(booleanLiteral: restrictedVoice != nil)
        if languageCodeArray.contains(initialLanguage) {
            languageRow.value = initialLanguage
        }else if languageCodeArray.contains("ja-JP") {
            languageRow.value = "ja-JP"
        }else{
            languageRow.value = languageCodeArray.first ?? ""
        }
        languageRow.hidden = Condition.function(["TitleLabelRow-\(targetID)", "EngineTypeAlertRow-\(targetID)"], { (form) -> Bool in
            if self.hideCache[targetID] ?? false { return true }
            return false
        })
        languageRow.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            if !StorefrontFeaturePolicy.allowsOptionalFeatures,
               RealmUtil.RealmBlock(block: { realm in
                   RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID)
                       .map { IrodoriConfiguration.isBufferedEngine($0.type) } ?? false
               }) { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let locale = row.value else {
                    return
                }
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) else {
                    return
                }
                var voiceNames:[String] = []
                var voiceName = ""
                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                    let voices = self.settingsSystemVoices().filter({$0.language == locale})
                    voiceNames = voices.map({$0.name})
                    voiceName = SystemVoiceSelection.voice(language: locale)?.name ?? voiceNames.first ?? ""
                    let available = SpeechLanguageEngineCatalog.engines(language: locale, systemLanguages: systemLanguages,
                        voicevox: VoicevoxCore.isAvailableOnThisOS, irodori: IrodoriConfiguration.supported).compactMap { $0.typeString }
                    if !available.contains(setting.type) { setting.type = available.first ?? "AVSpeechSynthesizer" }
                    if setting.type == "AVSpeechSynthesizer", let newVoice = SystemVoiceSelection.voice(language: locale) { setting.voiceIdentifier = newVoice.identifier }
                    setting.locale = locale
                }
                engineTypeRow.options = SpeechLanguageEngineCatalog.engines(language: locale, systemLanguages: systemLanguages,
                    voicevox: VoicevoxCore.isAvailableOnThisOS, irodori: IrodoriConfiguration.supported).compactMap { $0.typeString }
                engineTypeRow.value = setting.type
                engineTypeRow.updateCell()
                #if targetEnvironment(macCatalyst)
                let voiceIdentifierRow = self.form.rowBy(tag: "VoiceIdentifierAlertRow-\(targetID)") as? PushRow<String>
                #else
                let voiceIdentifierRow = self.form.rowBy(tag: "VoiceIdentifierAlertRow-\(targetID)") as? AlertRow<String>
                #endif
                if let voiceIdentifierRow = voiceIdentifierRow, setting.type == "AVSpeechSynthesizer" {
                    voiceIdentifierRow.options = voiceNames
                    voiceIdentifierRow.value = voiceName
                    voiceIdentifierRow.updateCell()
                }
            }
        })
        section <<< languageRow
        section <<< engineTypeRow
        #if targetEnvironment(macCatalyst)
        let voiceIdentifierRow = PushRow<String>("VoiceIdentifierAlertRow-\(targetID)")
        ConfigureCatalystSingleSelectionPushRow(voiceIdentifierRow)
        #else
        let voiceIdentifierRow = AlertRow<String>("VoiceIdentifierAlertRow-\(targetID)")
        voiceIdentifierRow.cancelTitle = NSLocalizedString("Cancel_button", comment: "Cancel")
        #endif
        voiceIdentifierRow.title = NSLocalizedString("SpeakSettingsViewController_VoiceIdentifierTitle", comment: "話者")
        voiceIdentifierRow.selectorTitle = NSLocalizedString("SpeakSettingsViewController_VoiceIdentifierDialogTitle", comment: "話者を選択してください")
        let voiceNameArray = settingsSystemVoices().filter({ $0.language == currentSetting.locale }).map({$0.name}).sorted()
        voiceIdentifierRow.options = voiceNameArray
        let voice = SystemVoiceSelection.voice(preferredIdentifier: currentSetting.voiceIdentifier, language: currentSetting.locale)
        let voiceName = voice?.name ?? ""
        voiceIdentifierRow.disabled = Condition(booleanLiteral: restrictedVoice != nil)
        if let restrictedVoice {
            voiceIdentifierRow.options = [restrictedVoice.name]
            voiceIdentifierRow.value = restrictedVoice.name
        } else if voiceNameArray.contains(voiceName) {
            voiceIdentifierRow.value = voiceName
        }else{
            voiceIdentifierRow.value = voiceNameArray.first ?? ""
        }
        voiceIdentifierRow.hidden = Condition.function(["TitleLabelRow-\(targetID)", "EngineTypeAlertRow-\(targetID)"], { (form) -> Bool in
            if self.hideCache[targetID] ?? false { return true }
            return IrodoriConfiguration.isBufferedEngine(self.currentEngineType(targetID: targetID))
        })
        voiceIdentifierRow.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            guard self.currentEngineType(targetID: targetID) == "AVSpeechSynthesizer" else { return }
            RealmUtil.RealmBlock { (realm) -> Void in
                guard let voiceName = row.value else {
                    return
                }
                guard let voice = self.settingsSystemVoices().filter({$0.language == currentSetting.locale && $0.name == voiceName}).first else {
                    return
                }
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID),
                      setting.type == "AVSpeechSynthesizer" else { return }
                RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                    setting.voiceIdentifier = voice.identifier
                }
            }
        })
        section <<< voiceIdentifierRow

        // スタイルは127個あり、その大半は手元に無い。選択肢を並べるのではなく、
        // 絞り込みと取得ができる専用の画面へ送る(VoicevoxStyleSelectViewController)。
        let voicevoxStyleRow = LabelRow("VoicevoxStyleRow-\(targetID)")
        voicevoxStyleRow.title = NSLocalizedString("SpeakSettingsViewController_VoicevoxStyleTitle", comment: "VOICEVOX話者")
        // 表示だけフォールバックして保存しないと画面と保存値が食い違うが、
        // かといって何でも書き換えると未取得のスタイルを指す設定を壊す。
        // その区別は resolveVoicevoxStyleLabel に閉じ込めてある。
        voicevoxStyleRow.value = self.resolveVoicevoxStyleLabel(targetID: targetID) ?? ""
        voicevoxStyleRow.hidden = Condition.function(["TitleLabelRow-\(targetID)", "EngineTypeAlertRow-\(targetID)"], { (form) -> Bool in
            if !StorefrontFeaturePolicy.allowsOptionalFeatures || (self.hideCache[targetID] ?? false) { return true }
            return self.currentEngineType(targetID: targetID) != "VOICEVOX"
        })
        voicevoxStyleRow.cellUpdate({ (cell, _) in
            cell.accessoryType = .disclosureIndicator
            cell.editingAccessoryType = cell.accessoryType
        })
        voicevoxStyleRow.onCellSelection({ [weak self] (_, row) in
            guard StorefrontFeaturePolicy.allowsOptionalFeatures, let self = self else { return }
            let nextViewController = VoicevoxStyleSelectViewController.instantiate(
                currentStyleId: SpeakerSettingsViewController.currentVoicevoxStyleId(targetID: targetID),
                onSelected: { styleId in
                    RealmUtil.RealmBlock { (realm) -> Void in
                        guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) else { return }
                        RealmUtil.WriteWith(realm: realm, withoutNotifying: [self.speakerSettingNotificationToken]) { (realm) in
                            setting.voiceIdentifier = String(styleId)
                        }
                    }
                    row.value = self.resolveVoicevoxStyleLabel(targetID: targetID) ?? ""
                    row.updateCell()
                })
            self.pushSpeakerChild(nextViewController)
        })
        #if !targetEnvironment(macCatalyst)
        let irodoriVoiceRow = LabelRow("IrodoriVoiceRow-\(targetID)") {
            $0.title = NSLocalizedString("IrodoriL10n_Irodori_TTS_voice", value: "Irodori-TTS voice", comment: "Irodori and AI interface")
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)", "EngineTypeAlertRow-\(targetID)"], { _ in
                !StorefrontFeaturePolicy.allowsOptionalFeatures || (self.hideCache[targetID] ?? false) || self.currentEngineType(targetID: targetID) != "IRODORI"
            })
        }.onCellSelection { [weak self] _, _ in
            guard StorefrontFeaturePolicy.allowsOptionalFeatures, let self, #available(iOS 16, *) else { return }
            RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
            let model: IrodoriVoiceRegistrationModel
            #if DEBUG && targetEnvironment(simulator)
            if IrodoriVoiceRegistrationUITestFixture.enabled { model = IrodoriVoiceRegistrationUITestFixture.makeModel(speakerID: targetID) }
            else { model = IrodoriVoiceRegistrationModel(speakerID: targetID) }
            #else
            model = IrodoriVoiceRegistrationModel(speakerID: targetID)
            #endif
            model.confirmationText = self.testText
            let confirmationText = self.testText
            let navigation = self.navigationController
            let controller = UIHostingController(rootView: IrodoriVoiceSelectionView(model: model, onChoose: { [weak navigation] in Self.finishVoiceLibrarySearch(navigation) { $0.popViewController(animated: true) } }, onCreate: { [weak navigation] mode in
                let creator: IrodoriVoiceRegistrationView
                #if DEBUG && targetEnvironment(simulator)
                if IrodoriVoiceRegistrationUITestFixture.enabled { creator = IrodoriVoiceRegistrationUITestFixture.view(speakerID: targetID, initialMode: mode, confirmationText: confirmationText) }
                else { creator = IrodoriVoiceRegistrationView(speakerID: targetID, initialMode: mode, confirmationText: confirmationText) }
                #else
                creator = IrodoriVoiceRegistrationView(speakerID: targetID, initialMode: mode, confirmationText: confirmationText)
                #endif
                Self.finishVoiceLibrarySearch(navigation) { $0.pushViewController(UIHostingController(rootView: creator), animated: true) }
            }))
            self.pushSpeakerChild(controller)
        }
        irodoriVoiceRow.cellUpdate { cell, row in
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityIdentifier = "IrodoriVoiceEntry"
            RealmUtil.RealmBlock { realm in
                let id = realm.object(ofType: RealmSpeakerSetting.self, forPrimaryKey: targetID)?.voiceIdentifier ?? ""
                if let asset = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: id) {
                    row.value = asset.displayName + (asset.isDeleted ? NSLocalizedString("IrodoriL10n_deleted", value: " (deleted)", comment: "Irodori and AI interface") : "")
                } else { row.value = (IrodoriVoiceAssetStore.isUnselectedVoice(id)) ? NSLocalizedString("IrodoriL10n_Voice_from_global_settings_none_selected_individually", value: "Voice from global settings (none selected individually)", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Voice_not_downloaded", value: "Voice not downloaded", comment: "Irodori and AI interface") }
                cell.detailTextLabel?.text = row.value
            }
        }
        section <<< irodoriVoiceRow
        section <<< IrodoriFallbackRow("IrodoriFallbackRow-\(targetID)") {
            $0.title = NSLocalizedString("IrodoriFallback_Title", comment: "代替のシステム音声")
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)", "EngineTypeAlertRow-\(targetID)"], { _ in
                !StorefrontFeaturePolicy.allowsOptionalFeatures || (self.hideCache[targetID] ?? false) || self.currentEngineType(targetID: targetID) != "IRODORI"
            })
        }.cellUpdate { cell, row in
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityIdentifier = "IrodoriFallbackEntry-" + targetID
            row.value = RealmUtil.RealmBlock { realm in
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) else { return "" }
                return IrodoriSystemFallbackViewController.selectionText(setting.irodoriFallbackVoiceIdentifier, language: setting.locale)
            }
            cell.descriptionLabel.text = row.value
            cell.noteLabel.text=NSLocalizedString("IrodoriUI_FallbackShortHelp",comment:"")+(IrodoriConfiguration.current.fallback ? "":"\n"+NSLocalizedString("IrodoriUI_FallbackStoppedHelp",comment:""))
        }.onCellSelection { [weak self] _, _ in
            self?.pushSpeakerChild(IrodoriSystemFallbackViewController(speakerID: targetID, previewText: self?.testText))
        }
        #endif
        section <<< voicevoxStyleRow
        appendAIProfileRows(to:section,id:targetID)
        section <<< ButtonRow("TestSpeechButtonRow-\(targetID)") {
            $0.title = NSLocalizedString("SpeakSettingsViewController_TestSpeechButtonTitle", comment: "発音テスト")
            $0.cell.textLabel?.numberOfLines = 0
            $0.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { (form) -> Bool in
                return self.hideCache[targetID] ?? false
            })
        }.onCellSelection({ (buttonCellOf, button) in
            RealmUtil.RealmBlock { (realm) -> Void in
                guard  let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) else {
                    return
                }
                print("testSpeech: volume: \(setting.volume), name: \(setting.name)")
                // 未取得のVOICEVOX話者では合成できない。黙って失敗すると
                // 「押しても無反応」にしか見えないので、取得へ繋ぐ。
                if setting.type == "VOICEVOX", let styleId = UInt32(setting.voiceIdentifier),
                   VoicevoxVoiceModelConsentDialog.presentIfNotDownloaded(
                        on: self, styleId: styleId,
                        onStarted: { [weak self] in self?.refreshAllVoicevoxStyleRows() }) {
                    return
                }
                self.testSpeech(pitch: setting.pitch, rate: setting.rate, volume: setting.volume, identifier: setting.voiceIdentifier, locale: setting.locale, type: setting.type, text: self.testText, fallbackVoiceIdentifier: setting.irodoriFallbackVoiceIdentifier)
            }
        })
        if !isDefaultSpeakerSetting {
            section <<< ButtonRow("RemoveButtonRow-\(targetID)") {
                $0.title = NSLocalizedString("SpeakerSettingsViewController_RemoveButtonRow", comment: "この話者の設定を削除")
                $0.cell.textLabel?.numberOfLines = 0
                $0.hidden = Condition.function(["TitleLabelRow-\(targetID)"], { (form) -> Bool in
                    return (self.hideCache[targetID] ?? false) || RealmUtil.RealmBlock { realm in RealmGlobalState.GetInstanceWith(realm:realm)?.defaultSpeakerID == targetID }
                })
            }.onCellSelection({ (buttonCellOf, button) in
                var settingName = ""
                RealmUtil.RealmBlock { (realm) -> Void in
                    if let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: targetID) {
                        settingName = setting.displayTitle
                    }
                }
                NiftyUtility.EasyDialogTwoButton(
                viewController: self,
                title: settingName,
                message: NSLocalizedString("SpeakSettingsViewController_ConifirmRemoveTitle", comment: "この設定を削除しますか？"),
                button1Title: NSLocalizedString("Cancel_button", comment: "Cancel"),
                button1Action: nil,
                button2Title: NSLocalizedString("OK_button", comment: "OK"),
                button2Action: { self.removeSpeakerSettings([targetID]) }
                )
            })
        }

        return section
    }

    func createSettingsTable(){
        let profileStart = ProcessInfo.processInfo.systemUptime
        defer { profileSettings("formConstructionInclusive",since:profileStart) }
        _ = form +++ Section()
        <<< LabelRow("SpeakerSearchHelp") {
            $0.title=NSLocalizedString("IrodoriL10n_Search_setting_names_voice_names_VOICEVOX_speaker_names_and_characte", value: "Search setting names, voice names, VOICEVOX speaker names, and character names. List order and search results are not refreshed during editing until you close the screen.", comment: "Irodori and AI interface")
            $0.cell.textLabel?.numberOfLines=0
        }
        <<< TextAreaRow("SpeakerTestText") {
            $0.placeholder = NSLocalizedString("SpeakSettingsTableViewController_ReadTheSentenceForTest", comment: "ここに書いた文をテストで読み上げます。")
            $0.value = testText
            $0.cell.textView.accessibilityIdentifier = "SpeakerTestText"
            $0.cell.textView.layer.borderWidth = 0.2
            $0.cell.textView.layer.cornerRadius = 10.0
            $0.cell.textView.layer.masksToBounds = true
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            if let value = row.value {
                self.testText = value
            }
        })
        <<< ButtonRow("SpeakerAddSetting") {
            $0.title = NSLocalizedString("SpeakSettingsViewController_AddNewSettingButtonTitle", comment: "新しく話者設定を追加する")
        }.onCellSelection({ (_, button) in
            DispatchQueue.main.async {
                NiftyUtility.EasyDialogTextInput2Button(
                    viewController: self,
                    title: NSLocalizedString("SpeakerSettingsViewController_AddNewSpeakerTitle", comment: "追加される話者の名前を入力してください"),
                    message: nil,
                    textFieldText: "",
                    placeHolder: NSLocalizedString("SpeakerSettingViewController_NameValidateErrorNil", comment: "名前に空文字列は設定できません"),
                    leftButtonText: NSLocalizedString("Cancel_button", comment: "Cancel"),
                    rightButtonText: NSLocalizedString("OK_button", comment: "OK"),
                    leftButtonAction: nil,
                    rightButtonAction: { (name) in
                        RealmUtil.RealmBlock { realm in
                            do {
                                let value=try RealmSpeakerSetting.create(realm:realm,displayName:name,inheritingDefaultRate:true)
                                let id=value.name
                                self.speakerSearch.searchBar.text="";self.speakerSearch.isActive=false;self.speakerQuery=""
                                self.refreshSpeakerSettingRows();self.pendingAddedScroll=id;self.toggleSpeaker(id)
                            } catch {
                                DispatchQueue.main.async {NiftyUtility.EasyDialogOneButton(viewController:self,title:error.localizedDescription,message:nil,buttonTitle:nil,buttonAction:nil)}
                            }
                        }
                    },
                    shouldReturnIsRightButtonClicked: true)
            }
        })
        <<< ButtonRow("AIVoiceCandidateEntry") {
            $0.title=NSLocalizedString("IrodoriL10n_Choose_speech_settings_AI_may_assign_to_characters", value: "Choose speech settings AI may assign to characters", comment: "Irodori and AI interface");$0.cell.textLabel?.numberOfLines=0
            $0.hidden = Condition.function([], { _ in !StorefrontFeaturePolicy.allowsOptionalFeatures })
        }.onCellSelection{[weak self] _,_ in
            guard StorefrontFeaturePolicy.allowsOptionalFeatures else { return }
            self?.navigationController?.pushViewController(AIVoiceCandidateViewController(style:.insetGrouped),animated:true)
        }
        <<< SwitchRow("SpeakerRateSync") {
            $0.title = NSLocalizedString("SpeakSettingsViewController_SyncRateSetting", comment: "速度設定を同期する")
            $0.value = SpeakerSettingsViewController.isRateSettingSync
            $0.cell.textLabel?.numberOfLines = 0
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            guard let value = row.value else {
                return
            }
            SpeakerSettingsViewController.isRateSettingSync = value
        })
        <<< SwitchRow("SpeakerVolumeSync") {
            $0.title = NSLocalizedString("SpeakSettingsViewController_SyncVolumeSetting", comment: "大きさ設定を同期する")
            $0.value = SpeakerSettingsViewController.isVolumeSettingSync
            $0.cell.textLabel?.numberOfLines = 0
        }.onChange({ (row) in
            guard !self.refreshingSettingRows else { return }
            guard let value = row.value else {
                return
            }
            SpeakerSettingsViewController.isVolumeSettingSync = value
        })

        refreshSpeakerSummaries()
    }

    /*
    // MARK: - Navigation

    // In a storyboard-based application, you will often want to do a little preparation before navigation
    override func prepare(for segue: UIStoryboardSegue, sender: Any?) {
        // Get the new view controller using segue.destination.
        // Pass the selected object to the new view controller.
    }
    */

}

/// Stores only an AVSpeechSynthesisVoice ID; it cannot reference another speaker or native engine.
final class IrodoriSystemFallbackViewController: UITableViewController {
    let speakerID: String
    private var voices: [AVSpeechSynthesisVoice] = []
    private var selected = ""
    private var language = "ja-JP"
    private let preview: Speaker
    private let previewText: String
    init(speakerID: String, previewText: String? = nil, preview: Speaker = Speaker()) {
        self.speakerID = speakerID; self.preview = preview
        self.previewText = previewText ?? NSLocalizedString("SpeakSettingsTableViewController_ReadTheSentenceForTest", comment: "試聴")
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    static func selectionText(_ id: String, language: String) -> String {
        if id.isEmpty { return NSLocalizedString("IrodoriFallback_Inherit", comment: "従来の動作") }
        if let voice = SystemVoiceSelection.exactVoice(identifier: id), SystemVoiceSelection.languageMatches(voice.language, language.isEmpty ? "ja-JP" : language) { return voice.name }
        return NSLocalizedString("IrodoriFallback_Unavailable", comment: "音声が未取得または言語が異なります")
    }
    static func rowDescription(_ id: String, language: String) -> String {
        var lines = [NSLocalizedString("IrodoriFallback_Title", comment: ""), selectionText(id, language: language), NSLocalizedString("IrodoriUI_FallbackShortHelp", comment: "")]
        if !IrodoriConfiguration.current.fallback { lines.append(NSLocalizedString("IrodoriUI_FallbackStoppedHelp", comment: "")) }
        return lines.joined(separator: "\n")
    }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("IrodoriFallback_Title", comment: "代替のシステム音声")
        tableView.accessibilityIdentifier = "IrodoriFallbackChoices"
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 120
        reloadSetting()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            SystemVoiceSelection.invalidate()
            let inventory = SystemVoiceSelection.availableVoices()
            DispatchQueue.main.async {
                guard let self else { return }
                self.voices = inventory.filter { SystemVoiceSelection.languageMatches($0.language, self.language) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                self.tableView.reloadData()
            }
        }
    }
    private func reloadSetting() {
        RealmUtil.RealmBlock { realm in
            guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: speakerID) else { return }
            selected = setting.irodoriFallbackVoiceIdentifier
            language = setting.locale.isEmpty ? "ja-JP" : setting.locale
        }
    }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); preview.Stop() }
    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { section == 2 ? voices.count + 1 : 1 }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0; cell.detailTextLabel?.numberOfLines = 0
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.detailTextLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.detailTextLabel?.adjustsFontForContentSizeCategory = true
        switch indexPath.section {
        case 0:
            cell.textLabel?.text = NSLocalizedString("IrodoriFallback_Help", comment: "適用範囲") + (IrodoriConfiguration.current.fallback ? "" : "\n" + NSLocalizedString("IrodoriUI_FallbackStoppedHelp", comment: ""))
            cell.detailTextLabel?.text = Self.selectionText(selected, language: language)
            cell.selectionStyle = .none
        case 1:
            cell.textLabel?.text = NSLocalizedString("IrodoriFallback_Preview", comment: "代替音声を試聴")
            cell.accessibilityIdentifier = "IrodoriFallbackPreview"
            cell.isUserInteractionEnabled = !selected.isEmpty
            cell.textLabel?.textColor = selected.isEmpty ? .secondaryLabel : view.tintColor
        default:
            let id = indexPath.row == 0 ? "" : voices[indexPath.row - 1].identifier
            cell.textLabel?.text = indexPath.row == 0 ? NSLocalizedString("IrodoriFallback_Inherit", comment: "従来の動作") : voices[indexPath.row - 1].name
            cell.detailTextLabel?.text = indexPath.row == 0 ? NSLocalizedString("IrodoriFallback_InheritHelp", comment: "個別指定なし") : voices[indexPath.row - 1].language
            cell.accessoryType = selected == id ? .checkmark : .none
            cell.accessibilityIdentifier = indexPath.row == 0 ? "IrodoriFallbackInherit" : "IrodoriFallbackVoice-" + id
        }
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        preview.Stop()
        if indexPath.section == 1 {
            RealmUtil.RealmBlock { realm in
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: speakerID), setting.type == "IRODORI", !setting.irodoriFallbackVoiceIdentifier.isEmpty else { return }
                preview.voice = SystemVoiceSelection.individualFallbackVoice(identifier: setting.irodoriFallbackVoiceIdentifier, language: setting.locale)
                preview.pitch = setting.pitch
                IrodoriFallbackRate.apply(to: preview, requestedType: "IRODORI", mainRate: setting.rate)
                preview.volume = setting.volume; preview.delay = 0
                preview.Speech(text: previewText)
            }
        } else if indexPath.section == 2 {
            let id = indexPath.row == 0 ? "" : voices[indexPath.row - 1].identifier
            RealmUtil.RealmBlock { realm in
                guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: speakerID), setting.type == "IRODORI" else { return }
                RealmUtil.WriteWith(realm: realm) { _ in setting.irodoriFallbackVoiceIdentifier = id }
                selected = id
            }
            tableView.reloadData()
        }
    }
}

final class SpeakerSelectionRecents {
    static let shared = SpeakerSelectionRecents()
    private(set) var ids: [String] = []
    func remember(_ id: String) { guard !id.isEmpty else { return }; ids.removeAll { $0 == id }; ids.insert(id, at: 0); ids = Array(ids.prefix(3)) }
}
// Both preparation and playback expose the same cancellable row action.
enum SpeakerAuditionAppearance {
    static func symbol(active: Bool) -> String { active ? "stop.circle" : "play.circle" }
    static func label(active: Bool, name: String) -> String { NSLocalizedString(active ? "SpeakerPicker_StopPreview" : "SpeakerPicker_Audition", comment: "") + " " + name }
    @MainActor static func configure(_ button: UIButton, id: String, activeID: String?, name: String) {
        let active = activeID == id
        button.setImage(UIImage(systemName: symbol(active: active)), for: .normal)
        button.isEnabled = activeID == nil || active
        button.accessibilityLabel = label(active: active, name: name)
        button.accessibilityValue = active ? NSLocalizedString("SpeakerPicker_PreviewActive", comment: "") : ""
    }
    @MainActor static func buttons(in view: UIView?) -> [UIButton] {
        guard let view else { return [] }
        if let button = view as? UIButton { return [button] }
        return view.subviews.flatMap { buttons(in: $0) }
    }
}

@MainActor protocol SpeakerAuditionOperating: AnyObject {
    func start()
    func stop()
}

@MainActor final class SpeakerAuditionSession {
    typealias Factory = (SpeakerSetting, String, @escaping () -> Void) -> SpeakerAuditionOperating
    private(set) var activeID: String?
    private var generation: UInt64 = 0
    private var operation: SpeakerAuditionOperating?
    var changed: (() -> Void)?
    private let factory: Factory
    private let beforeStart: () -> Void
    init(factory: Factory? = nil, beforeStart: (() -> Void)? = nil) {
        self.factory = factory ?? { voice, text, complete in
            #if DEBUG && targetEnvironment(simulator)
            if let fixture = IrodoriVoiceRegistrationUITestFixture.auditionOperation(complete: complete) { return fixture }
            #endif
            return LiveSpeakerAuditionOperation(voice: voice, text: text, complete: complete)
        }
        self.beforeStart = beforeStart ?? {
            VoicevoxCacheGenerator.shared.stop(reason: .stoppedAutomatically(NSLocalizedString("IrodoriL10n_Preview_speaker", value: "Preview speaker", comment: "Irodori and AI interface")))
            RealmUtil.RealmBlock { realm in StorySpeaker.shared.StopSpeech(realm: realm, stopAudioSession: true) }
        }
    }
    func toggle(id: String, voice: SpeakerSetting, text: String) {
        if activeID == id { stop(); return }
        guard activeID == nil else { return }
        generation &+= 1; let token = generation
        activeID = id; changed?() // Before SetText/native work, so the row immediately offers Stop.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == token, self.activeID == id else { return }
            self.beforeStart()
            guard self.generation == token, self.activeID == id else { return }
            let operation = self.factory(voice, text) { [weak self] in self?.finish(token: token) }
            self.operation = operation; operation.start()
        }
    }
    func stop() {
        generation &+= 1
        let old = operation; operation = nil; activeID = nil; changed?()
        old?.stop()
    }
    private func finish(token: UInt64) {
        guard generation == token, activeID != nil else { return }
        operation = nil; activeID = nil; changed?()
    }
}

@MainActor final class LiveSpeakerAuditionOperation: NSObject, SpeakerAuditionOperating, SpeakRangeDelegate {
    private let speaker = SpeechBlockSpeaker()
    private let voice: SpeakerSetting
    private let text: String
    private let complete: () -> Void
    private var ended = false
    init(voice: SpeakerSetting, text: String, complete: @escaping () -> Void) { self.voice = voice; self.text = text; self.complete = complete }
    func start() {
        guard !ended else { return }
        speaker.delegate = self
        speaker.SetText(content: text, withMoreSplitTargets: [], moreSplitMinimumLetterCount: Int.max, defaultSpeaker: voice, sectionConfigList: [], waitConfigList: [], sortedSpeechModArray: [])
        speaker.StartSpeech()
    }
    func stop() { guard !ended else { return }; ended = true; speaker.delegate = nil; speaker.StopSpeech() }
    private func finish() { guard !ended else { return }; ended = true; speaker.delegate = nil; complete() }
    nonisolated func willSpeakRange(range: NSRange) {} // This callback also occurs before native generation; do not call it playback-start.
    nonisolated func finishSpeak(isCancel: Bool, speechString: String) { Task { @MainActor [weak self] in self?.finish() } }
    nonisolated func interruptSpeak(reason: String) { Task { @MainActor [weak self] in self?.finish() } }
}

final class SpeakerSelectionViewController: UITableViewController, UISearchResultsUpdating {
    var personName: String?
    var selectedID: String?
    var showRecents = false
    var allowedIDs: Set<String>?
    var onSelect: ((String) -> Void)?
    private let search = UISearchController(searchResultsController: nil)
    private var rows: [SpeakerSettingsSummary] = []
    private var labels: [String: String] = [:]
    private let preview = SpeakerAuditionSession()
    private var inventoryTask: Task<Void, Never>?
    private var backgroundToken: NSObjectProtocol?
    var isAuditioning: Bool { preview.activeID != nil }
    @objc func stopAudition() { preview.stop() }
    private var query = ""
    private var displayed: [[SpeakerSettingsSummary]] = [[], []]
    override func viewDidLoad() {
        super.viewDidLoad()
        let baseTitle = NSLocalizedString("SpeakerPicker_Title", comment: "")
        title = personName.map { baseTitle + "（" + $0 + "）" } ?? baseTitle
        if let personName {
            let heading = UILabel(); heading.text = baseTitle + "（" + personName + "）"; heading.font = .preferredFont(forTextStyle: .headline)
            heading.adjustsFontForContentSizeCategory = true; heading.adjustsFontSizeToFitWidth = true; heading.minimumScaleFactor = 0.8
            heading.numberOfLines = 2; heading.textAlignment = .center; heading.lineBreakMode = .byTruncatingMiddle
            heading.accessibilityLabel = heading.text; navigationItem.titleView = heading
        }
        tableView.rowHeight = UITableView.automaticDimension; tableView.estimatedRowHeight = 72
        search.searchResultsUpdater = self; search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = NSLocalizedString("SpeakerPicker_Search", comment: "")
        search.searchBar.searchTextField.accessibilityIdentifier = "SharedSpeakerSearch"
        preview.changed = { [weak self] in self?.refreshRows() }
        navigationItem.searchController = search; navigationItem.hidesSearchBarWhenScrolling = false; definesPresentationContext = true
        backgroundToken = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.stopAudition() }
        NotificationCenter.default.addObserver(self, selector: #selector(storefrontChanged), name: StorefrontFeaturePolicy.changed, object: nil)
        reloadVoiceInventory()
    }
    @objc private func storefrontChanged() {
        stopAudition()
        reloadVoiceInventory()
    }
    private func reloadVoiceInventory() {
        inventoryTask?.cancel()
        inventoryTask = Task { [weak self] in
            let names = await Task.detached { Dictionary(AVSpeechSynthesisVoice.speechVoices().map { ($0.identifier, $0.name) }, uniquingKeysWith: { a, _ in a }) }.value
            guard let self, !Task.isCancelled else { return }
            RealmUtil.RealmBlock { realm in
                let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
                self.labels = RealmSpeakerSetting.selectionLabels(realm: realm)
                let styles = Dictionary(VoicevoxCore.cachedStyles.map { (String($0.styleId), $0.speakerName + " - " + $0.name) }, uniquingKeysWith: { a, _ in a })
                self.rows = realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").sorted(by: RealmSpeakerSetting.displayPrecedes).compactMap { setting in
                    guard self.allowedIDs?.contains(setting.name) != false else { return nil }
                    let voice: String
                    let engine: String
                    if let fallback = SpeakerSettingsSummary.restrictedSystemVoice(setting, allowsOptionalFeatures: StorefrontFeaturePolicy.allowsOptionalFeatures) {
                        voice = fallback.name
                        engine = SpeechEngineType.avSpeechSynthesizer.localizedName
                    } else {
                        engine = SpeakerSettingsSummary.engineDisplayName(forStoredType: setting.type)
                        if setting.type == "IRODORI" { voice = realm.object(ofType: RealmIrodoriVoiceAsset.self, forPrimaryKey: setting.voiceIdentifier)?.displayName ?? NSLocalizedString("SpeakerPicker_GlobalVoice", comment: "") }
                        else if setting.type == "VOICEVOX" { voice = styles[setting.voiceIdentifier] ?? setting.voiceIdentifier }
                        else { voice = names[setting.voiceIdentifier] ?? setting.voiceIdentifier }
                    }
                    let people = realm.objects(RealmManualDialoguePerson.self).filter("isDeleted = false AND speakerID = %@", setting.name).map(\.name)
                    return SpeakerSettingsSummary(setting: setting, standardID: standardID, engine: engine, voice: voice, people: Array(people))
                }
            }
            self.refreshRows()
        }
    }
    deinit { if let backgroundToken { NotificationCenter.default.removeObserver(backgroundToken) }; inventoryTask?.cancel() }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); stopAudition() }
    func updateSearchResults(for searchController: UISearchController) { query = searchController.searchBar.text ?? ""; refreshRows() }
    private func refreshRows() {
        let terms = SpeakerSettingsSummary.fold(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var filtered = rows.filter { $0.matches(terms) }
        if let id = preview.activeID, !filtered.contains(where: { $0.id == id }), let active = rows.first(where: { $0.id == id }) { filtered.insert(active, at: 0) }
        let byID = Dictionary(uniqueKeysWithValues: filtered.map { ($0.id, $0) })
        let recent = showRecents ? SpeakerSelectionRecents.shared.ids.compactMap { byID[$0] } : []
        let recentIDs = Set(recent.map(\.id))
        let next = [recent, filtered.filter { !recentIDs.contains($0.id) }]
        if displayed != next { displayed = next; tableView.reloadData() }
        else { displayed = next; syncPreviewButtons() }
    }
    private func values(_ section: Int) -> [SpeakerSettingsSummary] { displayed[section] }
    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { values(section).count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { section == 0 ? (displayed[0].isEmpty ? nil : NSLocalizedString("SpeakerPicker_Recent", comment: "")) : NSLocalizedString("SpeakerPicker_All", comment: "") }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let item = values(path.section)[path.row]; let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.textLabel?.text = labels[item.id] ?? item.name; cell.detailTextLabel?.text = item.engine + " · " + item.voice
        cell.textLabel?.numberOfLines = 0; cell.detailTextLabel?.numberOfLines = 0; cell.accessibilityIdentifier = "SharedSpeaker-" + item.id
        cell.accessibilityValue = item.id == selectedID ? NSLocalizedString("SpeakerPicker_Selected", comment: "") : ""
        let button = UIButton(type: .system); button.setImage(UIImage(systemName: "play.circle"), for: .normal)
        SpeakerAuditionAppearance.configure(button, id: item.id, activeID: preview.activeID, name: item.name)
        button.accessibilityIdentifier = "SharedSpeakerPreview-" + item.id
        button.addAction(UIAction { [weak self] _ in self?.audition(item.id) }, for: .touchUpInside)
        button.frame.size = CGSize(width: 44, height: 44)
        let mark = UIImageView(image: item.id == selectedID ? UIImage(systemName: "checkmark") : nil)
        mark.contentMode = .scaleAspectFit; mark.tintColor = .systemBlue; mark.accessibilityElementsHidden = true
        mark.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let stack = UIStackView(arrangedSubviews: [button, mark]); stack.spacing = 8; stack.frame.size = CGSize(width: 74, height: 44); cell.accessoryView = stack
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        let id = values(path.section)[path.row].id
        let exists = RealmUtil.RealmBlock { RealmSpeakerSetting.SearchFromWith(realm: $0, name: id) != nil }
        guard exists else { return }; preview.stop()
        if showRecents { SpeakerSelectionRecents.shared.remember(id) }; onSelect?(id)
        navigationController?.popViewController(animated: true)
    }
    private func syncPreviewButtons() {
        for cell in tableView.visibleCells {
            guard let path = tableView.indexPath(for: cell), path.section < displayed.count, path.row < displayed[path.section].count else { continue }
            let item = displayed[path.section][path.row]
            for button in SpeakerAuditionAppearance.buttons(in: cell.accessoryView) where button.accessibilityIdentifier?.hasPrefix("SharedSpeakerPreview-") == true {
                SpeakerAuditionAppearance.configure(button, id: item.id, activeID: preview.activeID, name: item.name)
            }
        }
    }
    func audition(_ id: String) {
        if preview.activeID == id { preview.stop(); return }
        guard preview.activeID == nil else { return }
        RealmUtil.RealmBlock { realm in
            guard let setting = RealmSpeakerSetting.SearchFromWith(realm: realm, name: id) else { return }
            preview.toggle(id: id, voice: SpeakerSetting(from: setting), text: NSLocalizedString("SpeakSettingsTableViewController_ReadTheSentenceForTest", comment: ""))
        }
    }
}

extension SpeakerSettingsViewController {
    private func appendAIProfileRows(to section:Section,id:String) {
        let prefix="SpeakerAI-"+id
        func hidden()->Condition {Condition.function(["TitleLabelRow-"+id,prefix+"Header"],{_ in (self.hideCache[id] ?? false) || !self.expandedAIProfiles.contains(id)})}
        section <<< ButtonRow(prefix+"Header") {
            $0.title=NSLocalizedString("IrodoriL10n_AI_voice_assignment", value: "AI voice assignment", comment: "Irodori and AI interface");$0.hidden=Condition.function(["TitleLabelRow-"+id],{_ in self.hideCache[id] ?? false})
        }.cellUpdate{cell,_ in cell.textLabel?.textAlignment = .left;cell.textLabel?.numberOfLines=0;cell.accessibilityIdentifier=prefix+"Header"}
        .onCellSelection{[weak self] _,row in
            guard let self else{return};if self.expandedAIProfiles.contains(id){self.expandedAIProfiles.remove(id)}else{self.expandedAIProfiles.insert(id)}
            for entry in section.allRows where entry.tag?.hasPrefix(prefix)==true {entry.evaluateHidden()};row.updateCell()
        }
        let setting=RealmUtil.RealmBlock{RealmSpeakerSetting.SearchFromWith(realm:$0,name:id)}
        section <<< SwitchRow(prefix+"Allowed") {
            $0.title=NSLocalizedString("IrodoriL10n_Allow_AI_to_assign_this_as_a_voice_candidate", value: "Allow AI to assign this as a voice candidate", comment: "Irodori and AI interface");$0.value=setting?.aiVoiceCandidate ?? false;$0.hidden=hidden();$0.cell.textLabel?.numberOfLines=0
        }.onChange{[weak self] row in
            guard let self,!self.refreshingSettingRows,let value=row.value else{return}
            RealmUtil.RealmBlock{realm in guard let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id) else{return}
                if value,let reason=SpeakerAIProfile.unavailableReason(setting,realm:realm){row.value=false;NiftyUtility.EasyDialogOneButton(viewController:self,title:reason,message:nil,buttonTitle:nil,buttonAction:nil);return}
                RealmUtil.WriteWith(realm:realm,withoutNotifying:[self.speakerSettingNotificationToken]){_ in setting.aiVoiceCandidate=value}
            }
        }
        section <<< LabelRow(prefix+"Info") {$0.title=NSLocalizedString("IrodoriL10n_Names_are_not_sent_to_AI_Fields_may_be_empty_or_unknown_Up_to_512_ch", value: "Names are not sent to AI. Fields may be empty or unknown. Up to 512 characters each and 4 KiB in total.", comment: "Irodori and AI interface");$0.hidden=hidden();$0.cell.textLabel?.numberOfLines=0;$0.cell.textLabel?.font = .preferredFont(forTextStyle:.caption1)}.cellUpdate{cell,row in
            RealmUtil.RealmBlock{realm in if let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id),SpeakerAIProfile.needsReview(setting){cell.textLabel?.text=NSLocalizedString("IrodoriL10n_The_voice_has_changed_This_setting_is_excluded_from_AI_candidates_un", value: "The voice has changed. This setting is excluded from AI candidates until you edit the attributes and confirm “Use current attributes with this voice”.", comment: "Irodori and AI interface")}else{cell.textLabel?.text=row.title}}
        }
        let labels=[NSLocalizedString("IrodoriL10n_Gender_impression", value: "Gender impression", comment: "Irodori and AI interface"),NSLocalizedString("IrodoriL10n_Age_impression", value: "Age impression", comment: "Irodori and AI interface"),NSLocalizedString("IrodoriL10n_Voice_characteristics_and_speaking_style", value: "Voice characteristics and speaking style", comment: "Irodori and AI interface"),NSLocalizedString("IrodoriL10n_Other_characteristics", value: "Other characteristics", comment: "Irodori and AI interface")]
        for (index,key) in SpeakerAIProfile.stringKeys.prefix(4).enumerated() {
            if index == 0 {
                section <<< PushRow<String>(prefix+key) {
                    $0.title=NSLocalizedString("IrodoriL10n_Gender_impression", value: "Gender impression", comment: "Irodori and AI interface");$0.value=SpeakerGenderImpression.normalized(setting?.aiGenderImpression ?? "");$0.options=SpeakerGenderImpression.allCases.map(\.rawValue);$0.hidden=hidden()
                    $0.displayValueFor={SpeakerGenderImpression(rawValue:$0 ?? "")?.title ?? SpeakerGenderImpression.unset.title}
                }.onChange{[weak self] row in
                    guard let self,!self.refreshingSettingRows else{return}
                    RealmUtil.RealmBlock{realm in if let current=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id){RealmUtil.WriteWith(realm:realm,withoutNotifying:[self.speakerSettingNotificationToken]){_ in current.aiGenderImpression=SpeakerGenderImpression.normalized(row.value ?? "");if current.aiVoiceBinding.isEmpty{current.aiVoiceBinding=SpeakerAIProfile.binding(current)}}}}
                }
                continue
            }
            section <<< LabelRow(prefix+key+"Label") {$0.title=labels[index];$0.hidden=hidden()}
            section <<< TextAreaRow(prefix+key) {
                $0.value=setting?.value(forKey:key) as? String ?? "";$0.placeholder=NSLocalizedString("IrodoriL10n_Not_set", value: "Not set", comment: "Irodori and AI interface");$0.hidden=hidden();$0.cell.textView.accessibilityLabel=labels[index];$0.cell.textView.accessibilityIdentifier=prefix+key
                $0.cell.textView.layer.borderWidth=0.5;$0.cell.textView.layer.borderColor=UIColor.separator.cgColor;$0.cell.textView.layer.cornerRadius=6
            }.onChange{[weak self] row in
                guard let self,!self.refreshingSettingRows,let value=row.value else{return}
                guard value.count<=512 else{self.aiProfileInputError(id);return}
                RealmUtil.RealmBlock{realm in guard let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id) else{return}
                    var profile=SpeakerAIProfile(setting)
                    switch index{case 0:profile.gender=value;case 1:profile.age=value;case 2:profile.features=value;default:profile.other=value}
                    guard profile.isValid else{self.aiProfileInputError(id);return}
                    RealmUtil.WriteWith(realm:realm,withoutNotifying:[self.speakerSettingNotificationToken]){_ in
                        profile.write(to:setting)
                        if setting.aiVoiceBinding.isEmpty {setting.aiVoiceBinding=SpeakerAIProfile.binding(setting)}
                    }
                }
            }
        }
        section <<< ButtonRow(prefix+"Fill") {$0.title=NSLocalizedString("IrodoriL10n_Fill_empty_fields_from_source_information", value: "Fill empty fields from source information", comment: "Irodori and AI interface");$0.hidden=hidden()}.onCellSelection{[weak self] _,_ in
            guard let self else{return};RealmUtil.Write{realm in if let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id){SpeakerAIProfile.fillEmptyFromSource(setting,realm:realm)}};self.refreshAIProfileRows(id)
        }
        section <<< ButtonRow(prefix+"Confirm") {$0.title=NSLocalizedString("IrodoriL10n_Use_current_attributes_with_this_voice", value: "Use current attributes with this voice", comment: "Irodori and AI interface");$0.hidden=hidden()}.onCellSelection{[weak self] _,_ in
            guard let self else{return};RealmUtil.Write{realm in if let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id){setting.aiVoiceBinding=SpeakerAIProfile.binding(setting)}};self.refreshAIProfileRows(id)
        }
    }
}

extension SpeakerSettingsViewController {
    private func aiProfileInputError(_ id:String){
        if let row=form.rowBy(tag:"SpeakerAI-"+id+"Info") as? LabelRow {row.title=NSLocalizedString("IrodoriL10n_Could_not_save_attributes_Shorten_them_to_512_characters_each_and_4", value: "Could not save attributes. Shorten them to 512 characters each and 4 KiB in total. Previously saved values were kept.", comment: "Irodori and AI interface");row.updateCell()}
    }
    private func refreshAIProfileRows(_ id:String) {
        let previous=refreshingSettingRows;refreshingSettingRows=true;defer{refreshingSettingRows=previous}
        RealmUtil.RealmBlock{realm in guard let setting=RealmSpeakerSetting.SearchFromWith(realm:realm,name:id) else{return}
            for key in SpeakerAIProfile.stringKeys.prefix(4){if let row=form.rowBy(tag:"SpeakerAI-"+id+key) as? TextAreaRow {row.value=setting.value(forKey:key) as? String ?? "";row.updateCell()}}
            if let row=form.rowBy(tag:"SpeakerAI-"+id+"aiGenderImpression") as? PushRow<String> {row.value=SpeakerGenderImpression.normalized(setting.aiGenderImpression);row.updateCell()}
            if let row=form.rowBy(tag:"SpeakerAI-"+id+"Allowed") as? SwitchRow {row.value=setting.aiVoiceCandidate;row.updateCell()}
            form.rowBy(tag:"SpeakerAI-"+id+"Info")?.updateCell()
        }
    }
}
