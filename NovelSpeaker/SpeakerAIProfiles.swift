import Foundation
import UIKit
import RealmSwift
import AVFoundation
import CryptoKit

enum SpeakerGenderImpression:String,CaseIterable,Codable {
    case unset="",masculine,feminine,androgynous,neutral,unspecified
    static func normalized(_ raw:String)->String {Self(rawValue:raw)?.rawValue ?? ""}
    var title:String {NSLocalizedString("SpeakerGender_"+(self == .unset ? "unset":rawValue),comment:"")}
}

struct SpeakerAIProfile: Codable, Equatable {
    var gender = "", age = "", features = "", other = ""
    static let stringKeys=["aiGenderImpression","aiAgeImpression","aiVoiceFeatures","aiOtherFeatures","aiVoiceBinding"]
    static let persistedKeys=stringKeys+["aiVoiceCandidate"]
    var values:[String] {[gender,age,features,other]}
    var isValid:Bool {values.allSatisfy{$0.count<=512 && $0.utf8.count<=2048} && values.reduce(0){$0+$1.utf8.count}<=4096}
    var isEmpty:Bool {values.allSatisfy{$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}}
    static func engineTitle(_ raw:String)->String {switch raw {case "IRODORI":return "Irodori-TTS";case "AVSpeechSynthesizer":return NSLocalizedString("SpeechEngineType_AVSpeechSynthesizer",value:"System voice",comment:"");default:return raw}}
    var payload:[String:String] {["gender_impression":gender,"age_impression":age,"voice_features":features,"other_features":other]}
    init(gender:String="",age:String="",features:String="",other:String="") {self.gender=SpeakerGenderImpression.normalized(gender);self.age=age;self.features=features;self.other=other}
    enum CodingKeys:String,CodingKey{case gender,age,features,other}
    init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        self.init(gender:try c.decodeIfPresent(String.self,forKey:.gender) ?? "",age:try c.decodeIfPresent(String.self,forKey:.age) ?? "",features:try c.decodeIfPresent(String.self,forKey:.features) ?? "",other:try c.decodeIfPresent(String.self,forKey:.other) ?? "")
    }
    init(_ setting:RealmSpeakerSetting) {self.init(gender:setting.aiGenderImpression,age:setting.aiAgeImpression,features:setting.aiVoiceFeatures,other:setting.aiOtherFeatures)}
    func write(to setting:RealmSpeakerSetting) {
        setting.aiGenderImpression=SpeakerGenderImpression.normalized(gender);setting.aiAgeImpression=age;setting.aiVoiceFeatures=features;setting.aiOtherFeatures=other
    }
    static func binding(_ setting:RealmSpeakerSetting)->String {setting.type+"|"+setting.voiceIdentifier}
    static func needsReview(_ setting:RealmSpeakerSetting)->Bool {!SpeakerAIProfile(setting).isEmpty && setting.aiVoiceBinding != binding(setting)}
    static func source(_ setting:RealmSpeakerSetting,realm:Realm)->Self {
        if setting.type=="IRODORI",let asset=realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:setting.voiceIdentifier),!asset.isDeleted,
           let compatibility=try? JSONDecoder().decode(IrodoriVoiceCompatibility.self,from:Data(asset.compatibilityJSON.utf8)),let info=compatibility.catalogInfo,
           let object=(try? JSONSerialization.jsonObject(with:Data(info.entryJSON.utf8))) as? [String:Any],let attrs=object["attributes"] as? [String:String] {
            return .init(gender:String((attrs["gender_impression"] ?? "").prefix(512)),age:String((attrs["age_impression"] ?? "").prefix(512)),features:String((attrs["voice_features"] ?? "").prefix(512)),other:String((attrs["voice_role"] ?? "").prefix(512)))
        }
        if setting.type=="VOICEVOX",let style=installedStyles().first(where:{String($0.id)==setting.voiceIdentifier}) {return .init(other:style.styleName)}
        return .init()
    }
    // Explicit action on existing settings; automatic only at the moment a new setting is made.
    static func fillEmptyFromSource(_ setting:RealmSpeakerSetting,realm:Realm) {
        let review=needsReview(setting)
        let seed=source(setting,realm:realm),current=Self(setting)
        Self(gender:current.gender.isEmpty ? seed.gender:current.gender,age:current.age.isEmpty ? seed.age:current.age,
             features:current.features.isEmpty ? seed.features:current.features,other:current.other.isEmpty ? seed.other:current.other).write(to:setting)
        if !review {setting.aiVoiceBinding=binding(setting)}
    }
    struct InstalledStyle:Equatable {let id:UInt32;let name:String;let styleName:String;let modelID:String}
    static func installedStyles()->[InstalledStyle] {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        guard let catalog=VoicevoxVoiceModelCatalogLoader.preferredCatalog() else{return []}
        let installed=VoicevoxVoiceModelStore.shared.storedModelIDs(readableFormats:VoicevoxVoiceModelCatalogLoader.readableVvmFormatVersions)
        var seen=Set<UInt32>()
        return catalog.voiceModels.filter{installed[$0.id] != nil}.flatMap{model in model.speakers.flatMap{speaker in speaker.styles.compactMap{style -> InstalledStyle? in
            guard seen.insert(style.styleId).inserted else{return nil}
            return .init(id:style.styleId,name:speaker.name+"（"+style.name+"）",styleName:style.name,modelID:model.id)
        }}}.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
        #endif
    }
    static func unavailableReason(_ setting:RealmSpeakerSetting,realm:Realm)->String? {
        if setting.isDeleted{return NSLocalizedString("IrodoriL10n_Deleted", value: "Deleted", comment: "Irodori and AI interface")}
        if needsReview(setting){return NSLocalizedString("IrodoriL10n_Review_attributes_after_changing_the_voice", value: "Review attributes after changing the voice", comment: "Irodori and AI interface")}
        if !Self(setting).isValid{return NSLocalizedString("IrodoriL10n_Attributes_are_too_long", value: "Attributes are too long", comment: "Irodori and AI interface")}
        switch setting.type {
        case "IRODORI":
            guard IrodoriConfiguration.supported else{return NSLocalizedString("IrodoriL10n_Unavailable_on_this_device", value: "Unavailable on this device", comment: "Irodori and AI interface")}
            guard let asset=realm.object(ofType:RealmIrodoriVoiceAsset.self,forPrimaryKey:setting.voiceIdentifier),!asset.isDeleted,
                  let path=asset.voiceFile?.filePath,FileManager.default.isReadableFile(atPath:path.path) else{return NSLocalizedString("IrodoriL10n_Reference_audio_not_downloaded_or_selected", value: "Reference audio not downloaded or selected", comment: "Irodori and AI interface")}
            guard !IrodoriConfiguration.current.model.isEmpty,FileManager.default.fileExists(atPath:IrodoriConfiguration.directory.appendingPathComponent(IrodoriConfiguration.current.model).path) else{return NSLocalizedString("IrodoriL10n_Main_model_not_downloaded", value: "Main model not downloaded", comment: "Irodori and AI interface")}
        case "VOICEVOX":
            guard installedStyles().contains(where:{String($0.id)==setting.voiceIdentifier}) else{return NSLocalizedString("IrodoriL10n_Voice_model_not_downloaded_or_unavailable_on_this_device", value: "Voice model not downloaded or unavailable on this device", comment: "Irodori and AI interface")}
        case "AVSpeechSynthesizer":
            if !setting.voiceIdentifier.isEmpty,SystemVoiceSelection.exactVoice(identifier:setting.voiceIdentifier)==nil{return NSLocalizedString("IrodoriL10n_System_voice_unavailable", value: "System voice unavailable", comment: "Irodori and AI interface")}
        default:return NSLocalizedString("IrodoriL10n_Unsupported_speech_engine", value: "Unsupported speech engine", comment: "Irodori and AI interface")
        }
        return nil
    }
}

struct SpeakerAICandidate:Equatable,Codable,Identifiable {
    let id:String, speakerID:String, title:String, engine:String, revision:String
    let profile:SpeakerAIProfile
    // Local UI fallback only; not part of the voice payload.
    var fallbackAvatarGender:String?=nil
    init(_ value:RealmSpeakerSetting,realm:Realm?=nil,standardID:String?=nil) {
        speakerID=value.name;title=value.displayTitle(standardID: standardID);engine=value.type;profile=SpeakerAIProfile(value)
        // Legacy primary keys may be free names. Only opaque IDs and the four attributes are sent.
        id="v-"+AIAnalysisSnapshot.digest(value.name).prefix(24)
        revision=AIAnalysisSnapshot.digest([SpeakerAIProfile.binding(value),value.aiVoiceBinding,String(value.pitch),String(value.rate),String(value.volume),value.locale,String(value.aiVoiceCandidate),profile.values.joined(separator:"\u{1f}")].joined(separator:"|"))
        if profile.gender.isEmpty,let realm,let group=ManualDialogueAvatar.initialArtworkCategory(speaker:value,realm:realm){fallbackAvatarGender=group == .masculine ? "masculine" : group == .feminine ? "feminine" : nil}
    }
    var payload:[String:String] {profile.payload.merging(["candidate_id":id]){a,_ in a}}
    static func available(realm:Realm)->[Self] {
        let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
        return realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND aiVoiceCandidate = true").sorted(by:RealmSpeakerSetting.displayPrecedes)
            .filter{SpeakerAIProfile.unavailableReason($0,realm:realm)==nil}.map{Self($0,realm:realm,standardID:standardID)}
    }
}

final class AIVoiceCandidateViewController:UITableViewController,UISearchResultsUpdating {
    private let search=UISearchController(searchResultsController:nil)
    private var rows:[(id:String,title:String,engine:String,allowed:Bool,reason:String?,profile:SpeakerAIProfile)]=[]
    override func viewDidLoad() {
        super.viewDidLoad();title=NSLocalizedString("IrodoriL10n_Speech_settings_AI_may_assign", value: "Speech settings AI may assign", comment: "Irodori and AI interface")
        tableView.accessibilityIdentifier="AIVoiceCandidateList";tableView.rowHeight=UITableView.automaticDimension;tableView.estimatedRowHeight=90
        search.obscuresBackgroundDuringPresentation=false;search.searchResultsUpdater=self;search.searchBar.placeholder=NSLocalizedString("IrodoriL10n_Search_names_and_voice_attributes", value: "Search names and voice attributes", comment: "Irodori and AI interface")
        search.searchBar.searchTextField.accessibilityIdentifier="AIVoiceCandidateSearch";navigationItem.searchController=search;navigationItem.hidesSearchBarWhenScrolling=false
        navigationItem.rightBarButtonItem=UIBarButtonItem(title:NSLocalizedString("IrodoriL10n_Batch_actions", value: "Batch actions", comment: "Irodori and AI interface"),style:.plain,target:self,action:#selector(bulk))
        reload()
    }
    override func viewWillAppear(_ animated:Bool){super.viewWillAppear(animated);reload()}
    func updateSearchResults(for searchController:UISearchController){reload()}
    private func reload() {
        let query=search.searchBar.text ?? ""
        rows=RealmUtil.RealmBlock { realm in
            let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
            return realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false").sorted(by:RealmSpeakerSetting.displayPrecedes).compactMap { value in
                let profile=SpeakerAIProfile(value)
                let title=value.displayTitle(standardID: standardID)
                guard query.isEmpty || ([title,SpeakerGenderImpression(rawValue:profile.gender)?.title ?? ""]+profile.values).contains(where:{$0.localizedStandardContains(query)}) else{return nil}
                return (value.name,title,value.type,value.aiVoiceCandidate,SpeakerAIProfile.unavailableReason(value,realm:realm),profile)
            }
        };tableView.reloadData()
    }
    override func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int)->Int{rows.count}
    override func tableView(_ tableView:UITableView,titleForHeaderInSection section:Int)->String?{NSLocalizedString("IrodoriL10n_Only_allowed_speech_settings_are_sent_to_AI_Newly_created_settings_a", value: "Only allowed speech settings are sent to AI. Newly created settings are enabled. Existing selections are kept.", comment: "Irodori and AI interface")}
    override func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath)->UITableViewCell {
        let row=rows[indexPath.row],cell=UITableViewCell(style:.subtitle,reuseIdentifier:nil)
        cell.textLabel?.text=row.title;cell.textLabel?.numberOfLines=0
        cell.detailTextLabel?.text=([SpeakerAIProfile.engineTitle(row.engine)]+[SpeakerGenderImpression(rawValue:row.profile.gender)?.title ?? ""]+Array(row.profile.values.dropFirst()).filter{!$0.isEmpty}+[row.reason ?? ""]).filter{!$0.isEmpty}.joined(separator:NSLocalizedString("IrodoriL10n_Text", value: " · ", comment: "Irodori and AI interface"))
        cell.detailTextLabel?.numberOfLines=0;cell.textLabel?.adjustsFontForContentSizeCategory=true;cell.detailTextLabel?.adjustsFontForContentSizeCategory=true
        let toggle=UISwitch();toggle.isOn=row.allowed;toggle.isEnabled=row.reason==nil || row.allowed;toggle.accessibilityLabel=row.title+NSLocalizedString("IrodoriL10n_allow_as_an_AI_candidate", value: " — allow as an AI candidate", comment: "Irodori and AI interface");toggle.accessibilityIdentifier="AIVoiceCandidate-"+row.id
        toggle.addAction(UIAction{[weak self] _ in self?.set([row.id],enabled:toggle.isOn)},for:.valueChanged)
        cell.accessoryView=toggle;return cell
    }
    override func tableView(_ tableView:UITableView,didSelectRowAt indexPath:IndexPath) {
        let editor=SpeakerSettingsViewController();editor.initialSpeakerID=rows[indexPath.row].id;navigationController?.pushViewController(editor,animated:true)
    }
    private func set(_ ids:[String],enabled:Bool) {
        RealmUtil.Write{realm in for id in ids {if let setting=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id),!setting.isDeleted,
            !enabled || SpeakerAIProfile.unavailableReason(setting,realm:realm)==nil {setting.aiVoiceCandidate=enabled}}};reload()
    }
    @objc private func bulk() {
        let sheet=UIAlertController(title:NSLocalizedString("IrodoriL10n_Change_displayed_speech_settings", value: "Change displayed speech settings", comment: "Irodori and AI interface"),message:NSLocalizedString("IrodoriL10n_Filter_targets_by_search_results_and_engine_Unavailable_settings_wil", value: "Filter targets by search results and engine. Unavailable settings will not be enabled.", comment: "Irodori and AI interface"),preferredStyle:.actionSheet)
        for engine in [NSLocalizedString("IrodoriL10n_All", value: "All", comment: "Irodori and AI interface"),"AVSpeechSynthesizer","VOICEVOX","IRODORI"] {
            let ids=rows.filter{engine==NSLocalizedString("IrodoriL10n_All", value: "All", comment: "Irodori and AI interface") || $0.engine==engine}.map(\.id)
            for on in [true,false] {sheet.addAction(UIAlertAction(title:SpeakerAIProfile.engineTitle(engine)+NSLocalizedString("IrodoriL10n_Text_98aa8c", value: " — ", comment: "Irodori and AI interface")+(on ? NSLocalizedString("IrodoriL10n_Allow_as_candidates", value: "Allow as candidates", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_Remove", value: "Remove", comment: "Irodori and AI interface")),style:.default){[weak self] _ in self?.set(ids,enabled:on)})}
        }
        sheet.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));sheet.popoverPresentationController?.barButtonItem=navigationItem.rightBarButtonItem;present(sheet,animated:true)
    }
}

final class VoicevoxBatchSpeakerViewController:UITableViewController {
    private var rows:[SpeakerAIProfile.InstalledStyle]=[], selected=Set<UInt32>(),names:[UInt32:String]=[:],registered:[UInt32:Int]=[:],messages:[UInt32:String]=[:]
    override func viewDidLoad(){super.viewDidLoad();title=NSLocalizedString("IrodoriL10n_Add_downloaded_speakers_and_styles", value: "Add downloaded speakers and styles", comment: "Irodori and AI interface");tableView.accessibilityIdentifier="VoicevoxBatchSpeakers";tableView.rowHeight=UITableView.automaticDimension;tableView.estimatedRowHeight=80
        rows=SpeakerAIProfile.installedStyles()
        RealmUtil.RealmBlock{realm in
            let settings=realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false")
            var used=Set(settings.map(\.displayTitle))
            for row in rows {
                registered[row.id]=settings.filter("type = 'VOICEVOX' AND voiceIdentifier = %@",String(row.id)).count
                if registered[row.id]==0{selected.insert(row.id)}
                var name=row.name,n=2;while used.contains(name){name=row.name+"（\(n)）";n+=1};used.insert(name);names[row.id]=name
            }
        }
        navigationItem.rightBarButtonItem=UIBarButtonItem(title:NSLocalizedString("IrodoriL10n_Register", value: "Register", comment: "Irodori and AI interface"),style:.done,target:self,action:#selector(confirm))
    }
    override func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int)->Int{rows.count}
    override func tableView(_ tableView:UITableView,titleForHeaderInSection section:Int)->String?{NSLocalizedString("IrodoriL10n_Only_downloaded_voices_are_shown_Already_registered_voices_are_initi", value: "Only downloaded voices are shown. Already registered voices are initially excluded. Select one to create another setting for the same voice. Use the edit button on the right to change its new name. New settings become AI candidates.", comment: "Irodori and AI interface")}
    override func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath)->UITableViewCell {
        let row=rows[indexPath.row],cell=UITableViewCell(style:.subtitle,reuseIdentifier:nil)
        cell.textLabel?.text=(selected.contains(row.id) ? "☑︎ ":"☐ ")+(names[row.id] ?? row.name);cell.textLabel?.numberOfLines=0
        cell.detailTextLabel?.text=messages[row.id] ?? ("VVM "+row.modelID+NSLocalizedString("IrodoriL10n_Text", value: " · ", comment: "Irodori and AI interface")+(registered[row.id,default:0]>0 ? String(format: NSLocalizedString("IrodoriL10n_Registered_0b667d", value: "Registered: %@", comment: "Irodori and AI interface"), String(describing: registered[row.id]!)):NSLocalizedString("IrodoriL10n_Not_registered", value: "Not registered", comment: "Irodori and AI interface")));cell.detailTextLabel?.numberOfLines=0
        cell.accessoryType = .detailButton;cell.accessibilityIdentifier="VoicevoxBatch-\(row.id)";cell.accessibilityTraits = selected.contains(row.id) ? [.button,.selected]:[.button]
        return cell
    }
    override func tableView(_ tableView:UITableView,didSelectRowAt indexPath:IndexPath){let id=rows[indexPath.row].id;if selected.contains(id){selected.remove(id)}else{selected.insert(id)};tableView.reloadRows(at:[indexPath],with:.none)}
    override func tableView(_ tableView:UITableView,accessoryButtonTappedForRowWith indexPath:IndexPath){
        let id=rows[indexPath.row].id,alert=UIAlertController(title:NSLocalizedString("IrodoriL10n_Name_for_new_speech_setting", value: "Name for new speech setting", comment: "Irodori and AI interface"),message:nil,preferredStyle:.alert);alert.addTextField{$0.text=self.names[id]}
        alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface"),style:.default){[weak self] _ in self?.names[id]=alert.textFields?.first?.text ?? "";self?.tableView.reloadData()});present(alert,animated:true)
    }
    @objc private func confirm(){guard !selected.isEmpty else{return};let duplicate=selected.filter{registered[$0,default:0]>0}.count
        let alert=UIAlertController(title:String(format: NSLocalizedString("IrodoriL10n_Register_speech_settings", value: "Register speech settings (%@)?", comment: "Irodori and AI interface"), String(describing: selected.count)),message:String(format: NSLocalizedString("IrodoriL10n_Existing_settings_will_not_change_Additional_settings_using_already", value: "Existing settings will not change. Additional settings using already registered voices: %@", comment: "Irodori and AI interface"), String(describing: duplicate)),preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),style:.cancel));alert.addAction(UIAlertAction(title:NSLocalizedString("IrodoriL10n_Register", value: "Register", comment: "Irodori and AI interface"),style:.default){[weak self] _ in self?.apply()});present(alert,animated:true)
    }
    private func apply(){
        for row in rows where selected.contains(row.id) {
            let result:Result<Void,Error>=RealmUtil.RealmBlock{realm in Result {
                guard SpeakerAIProfile.installedStyles().contains(where:{$0.id==row.id}) else{throw AIAnalysisError.stale}
                let count=realm.objects(RealmSpeakerSetting.self).filter("isDeleted = false AND type = 'VOICEVOX' AND voiceIdentifier = %@",String(row.id)).count
                guard count==registered[row.id,default:0] else{throw AIAnalysisError.stale}
                try realm.write {
                    let setting=try RealmSpeakerSetting.create(realm:realm,displayName:names[row.id] ?? row.name,inheritingDefaultRate:true)
                    setting.type="VOICEVOX";setting.voiceIdentifier=String(row.id);SpeakerAIProfile.fillEmptyFromSource(setting,realm:realm)
                }
            }}
            switch result {case .success:selected.remove(row.id);registered[row.id,default:0]+=1;messages[row.id]=NSLocalizedString("IrodoriL10n_Registered_517322", value: "Registered", comment: "Irodori and AI interface")
            case .failure(let error):messages[row.id]=error.localizedDescription}
        };tableView.reloadData()
    }
}


import SwiftUI
@available(iOS 16, *)
struct AIVoiceCandidateScreen:UIViewControllerRepresentable {
    func makeUIViewController(context:Context)->AIVoiceCandidateViewController{AIVoiceCandidateViewController(style:.insetGrouped)}
    func updateUIViewController(_ uiViewController:AIVoiceCandidateViewController,context:Context){}
}
@available(iOS 16, *)
struct AIPersonVoicePicker:UIViewControllerRepresentable {
    let name:String,selectedID:String?
    let onChoose:(String?)->Void,onCancel:()->Void
    func makeUIViewController(context:Context)->UINavigationController {
        let picker=SpeakerSelectionViewController(style:.insetGrouped);picker.personName=name;picker.selectedID=selectedID;picker.showRecents=true;picker.onSelect={onChoose($0)}
        picker.navigationItem.leftBarButtonItem=UIBarButtonItem(title:NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),primaryAction:UIAction{_ in onCancel()})
        picker.navigationItem.rightBarButtonItem=UIBarButtonItem(title:NSLocalizedString("IrodoriL10n_Not_specified_54a824", value: "Not specified", comment: "Irodori and AI interface"),primaryAction:UIAction{_ in onChoose(nil)})
        return UINavigationController(rootViewController:picker)
    }
    func updateUIViewController(_ uiViewController:UINavigationController,context:Context){}
}
