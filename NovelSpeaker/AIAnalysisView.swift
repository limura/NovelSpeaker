#if DEBUG && targetEnvironment(simulator)
import RealmSwift
#endif
import SwiftUI

// Main-thread ownership shared by playback, manual generation, and foreground AI work.
@MainActor final class AppIdleTimerCoordinator {
    static let shared=AppIdleTimerCoordinator(read:{UIApplication.shared.isIdleTimerDisabled},write:{UIApplication.shared.isIdleTimerDisabled=$0})
    private let read:()->Bool,write:(Bool)->Void
    private var owners=Set<String>()
    private var baseline:Bool?
    init(read:@escaping()->Bool,write:@escaping(Bool)->Void){self.read=read;self.write=write}
    func set(_ disabled:Bool,owner:String) {
        if disabled {
            if owners.isEmpty{baseline=read()}
            owners.insert(owner);write(true)
        } else if owners.remove(owner) != nil {
            if owners.isEmpty {if let baseline{write(baseline)};baseline=nil}
            else{write(true)}
        }
    }
}

@available(iOS 16, *)
@MainActor struct AICompatibleSetupView:View {
    @ObservedObject var store:AIConnectionStore
    var editingID:UUID? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var url=""
    @State private var key=""
    @State private var context=""
    @State private var backend:AICompatibleBackend = .automatic
    @State private var clearKey=false
    @State private var error:String?
    var body:some View {
        NavigationStack {
            Form {
                Section(NSLocalizedString("IrodoriL10n_LM_Studio_OpenAI_compatible", value: "LM Studio / OpenAI-compatible", comment: "Irodori and AI interface")) {
                    TextField(NSLocalizedString("IrodoriL10n_Server_URL", value: "Server URL", comment: "Irodori and AI interface"),text:$url).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).accessibilityIdentifier("AICompatibleURL")
                    SecureField(editingID==nil ? NSLocalizedString("IrodoriL10n_API_key_only_if_required_by_the_server", value: "API key (only if required by the server)", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_New_API_key_leave_empty_to_keep_it_only_for_the_same_URL", value: "New API key (leave empty to keep it only for the same URL)", comment: "Irodori and AI interface"),text:$key).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if editingID != nil {Toggle(NSLocalizedString("IrodoriL10n_Delete_saved_API_key", value: "Delete saved API key", comment: "Irodori and AI interface"),isOn:$clearKey)}
                    Group {
                        Picker(NSLocalizedString("IrodoriL10n_Server_type", value: "Server type", comment: "Irodori and AI interface"),selection:$backend){ForEach(AICompatibleBackend.allCases,id:\.self){Text($0.label).tag($0)}}.pickerStyle(.menu).accessibilityIdentifier("AICompatibleBackend")
                        LabeledContent(NSLocalizedString("IrodoriL10n_Fallback_context_limit_optional", value: "Fallback context limit (optional)", comment: "Irodori and AI interface")){TextField(NSLocalizedString("IrodoriL10n_Not_specified", value: "Not specified", comment: "Irodori and AI interface"),text:$context).keyboardType(.numberPad).accessibilityIdentifier("AICompatibleContextFallback")}
                        Text(NSLocalizedString("IrodoriL10n_The_loaded_capacity_reported_by_the_server_takes_priority_Otherwise", value: "The loaded capacity reported by the server takes priority. Otherwise this fallback is used, or 8,192 if empty. This does not change the server's load settings.", comment: "Irodori and AI interface")).font(.footnote)
                    }
                    
                    Text(NSLocalizedString("IrodoriL10n_Only_HTTPS_or_an_explicitly_specified_local_connection_is_allowed_HT", value: "Only HTTPS or an explicitly specified local connection is allowed. HTTP is not encrypted. API keys may be sent over HTTP only to loopback on this device. Adding a connection does not contact the server.", comment: "Irodori and AI interface")).font(.footnote)
                }
                if let error{Text(error).foregroundStyle(.red)}
            }.navigationTitle(editingID == nil ? NSLocalizedString("IrodoriL10n_Add_connection", value: "Add connection", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Edit_connection", value: "Edit connection", comment: "Irodori and AI interface"))
                .toolbar {
                    ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){dismiss()}}
                    ToolbarItem(placement:.confirmationAction){Button(editingID == nil ? NSLocalizedString("IrodoriL10n_Add", value: "Add", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface")){
                        do{let raw=context.trimmingCharacters(in:.whitespacesAndNewlines);let size=raw.isEmpty ? nil : Int(raw);guard raw.isEmpty || size != nil else{throw AIAnalysisError.contextLimit};if let editingID{try store.updateCompatible(editingID,baseURL:url,key:clearKey ? "" : (key.isEmpty ? nil : key),context:size,backend:backend)}else{_ = try store.addCompatible(baseURL:url,key:key,context:size,backend:backend)};key="";dismiss()}
                        catch{self.error=AIChatGPTConnection.errorMessage(error)}
                    }.accessibilityIdentifier("AICompatibleSave")}
                }.onAppear{if let editingID,let row=try? store.record(editingID){url=row.baseURL ?? "";context=row.contextLimit.map(String.init) ?? "";backend=row.compatibleBackend}}
                .onDisappear{key=""}
        }
    }
}
enum AIAnalysisFailurePresentation {case modal,inline}

/// Both analysis entry points use the same modal presentation and layout.
/// Interactive dismissal is disabled; cancellation always goes through the
/// session so that its request/idle-timer lifecycle is closed as well.
@MainActor private struct AIAnalysisProgressModal:View {
    let progress:String,notice:String,cancelLabel:String
    var capacity:AIEffectiveCapacity?=nil
    let cancel:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:20) {
            ScrollView {VStack(alignment:.leading,spacing:20) {
                Text(NSLocalizedString("IrodoriL10n_Contacting_AI",value:"Contacting AI",comment:"Irodori and AI interface")).font(.title2).accessibilityAddTraits(.isHeader)
                ProgressView()
                Text(progress.isEmpty ? NSLocalizedString("IrodoriL10n_Preparing_request",value:"Preparing request…",comment:"Irodori and AI interface") : progress).accessibilityIdentifier("AIAnalysisWaitProgress")
                if let capacity {Text(String(format:NSLocalizedString("IrodoriL10n_Context",value:"Context: %@ (%@)",comment:"Irodori and AI interface"),String(describing:capacity.context),String(describing:capacity.source))).font(.footnote)}
                Text(notice).font(.footnote).accessibilityIdentifier("AIAnalysisKeepOpen")
            }.frame(maxWidth:.infinity,alignment:.leading)}.accessibilityIdentifier("AIAnalysisWaiting")
            Button(action:cancel){Text(cancelLabel).frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())}.accessibilityIdentifier("AIAnalysisCancel")
        }.padding(24).interactiveDismissDisabled(true)
    }
}
@MainActor final class AIAnalysisSession:ObservableObject {
    @Published var running=false
    @Published var progress=""
    @Published var message:String?
    @Published private(set) var result:AIAnalysisResult?
    @Published private(set) var failure:AIAnalysisFailure?
    @Published private(set) var capacity:AIEffectiveCapacity?
    private var task:Task<Void,Never>?,generation=UUID()
    private(set) var connectionIdentity:String?
    private let idleTimer:AppIdleTimerCoordinator
    private var awakeOwner:String?
    init(idleTimer:AppIdleTimerCoordinator?=nil){self.idleTimer=idleTimer ?? .shared}
    private func releaseAwake(){if let owner=awakeOwner{idleTimer.set(false,owner:owner);awakeOwner=nil}}
    deinit {
        task?.cancel()
        if let owner=awakeOwner {let coordinator=idleTimer;Task{@MainActor in coordinator.set(false,owner:owner)}}
    }
    func becameInactive(){guard running else{return};cancel();message=NSLocalizedString("IrodoriL10n_Cancelled_because_the_app_became_inactive_Keep_this_screen_open_and", value: "Cancelled because the app became inactive. Keep this screen open and run it again if needed. Nothing was resent automatically.", comment: "Irodori and AI interface")}

    func cancel(){releaseAwake();generation=UUID();task?.cancel();task=nil;running=false;result=nil;failure=nil;progress=NSLocalizedString("IrodoriL10n_Cancelled_Results_were_not_applied", value: "Cancelled. Results were not applied.", comment: "Irodori and AI interface")}
    func restore(_ value:AIAnalysisResult,identity:String){reset();result=value;connectionIdentity=identity}
    func reset(){cancel();progress="";message=nil;connectionIdentity=nil;capacity=nil}
    func replaceCompletedResult(_ value:AIAnalysisResult){guard !running else{return};result=value}
    func reportFailure(_ error:Error,mode:AIAnalysisMode,connectionID:String?) {
        releaseAwake();result=nil
        if error is CancellationError{failure=nil;message=NSLocalizedString("IrodoriL10n_AI_analysis_cancelled", value: "AI analysis cancelled.", comment: "Irodori and AI interface")}
        else {let value=AIAnalysisFailure.make(error,mode:mode,connectionID:connectionID);failure=value;message=value.title+"\n"+value.explanation+"\n"+value.guidance}
        // The failure value is ready before a view observes the waiting state end.
        running=false
    }
    func start(snapshot:AIAnalysisSnapshot,mode:AIAnalysisMode,context:Int,client:AITextCompleting,identity:String,onlyUnassigned:Bool=false,beforePresent:((AIAnalysisResult)throws->Void)?=nil) {
        guard !running else{return}
        generation=UUID();let ticket=generation
        awakeOwner="ai-inference-"+ticket.uuidString;idleTimer.set(true,owner:awakeOwner!)
        running=true;result=nil;failure=nil;message=nil;connectionIdentity=identity;capacity=nil
        task=Task { [weak self] in
            do {
                let value=try await AIAnalysisRunner.run(snapshot:snapshot,mode:mode,context:context,client:client,onlyUnassigned:onlyUnassigned,capacityUpdate:{[weak self] value in guard let self,self.generation==ticket else{return};self.capacity=value}){[weak self] done,total in guard let self,self.generation==ticket else{return};self.progress=String(format: NSLocalizedString("IrodoriL10n_Progress_the_number_of_chunks_may_change", value: "Progress: %@ / %@ (the number of chunks may change)", comment: "Irodori and AI interface"), String(describing: done), String(describing: total))}
                guard let self,self.generation==ticket,!Task.isCancelled else{return}
                try beforePresent?(value)
                self.releaseAwake();self.result=value;self.running=false;self.progress=NSLocalizedString("IrodoriL10n_All_results_received_Review_them_and_choose_which_to_apply", value: "All results received. Review them and choose which to apply.", comment: "Irodori and AI interface")
            } catch {
                guard let self,self.generation==ticket else{return}
                self.reportFailure(error,mode:mode,connectionID:client.diagnosticConnectionID)
            }
        }
    }
}
@available(iOS 16, *)
@MainActor struct AIAnalysisView:View {
    let novelID:String,initialChapter:Int,mode:AIAnalysisMode
    let load:(Int)throws->AIAnalysisSnapshot
    let apply:(AIAnalysisSnapshot,AIAnalysisResult,Set<String>,[String:String])throws->AIAnalysisApplySummary
    @ObservedObject var store:AIConnectionStore
    let chatGPT:AIChatGPTConnection,compatible:AICompatibleConnection
    let integratedDialogue:Bool
    let legacyReviewOnly:Bool
    let onFinished:(()->Void)?
    let addPerson:((String)throws->AIAnalysisPerson)?
    let failurePresentation:AIAnalysisFailurePresentation
    let onChoosePage:(()->Void)?
    var onBatch:(()->Void)?
    @State private var returnToSource=false
    @State private var dismissedFailureID:UUID?
    @StateObject private var session=AIAnalysisSession()
    @State private var snapshot:AIAnalysisSnapshot?
    @State private var selectedConnection=""
    @State private var reviewDraft=AIDialogueReviewDraft()
    @State private var correctingQuote:AIQuoteProposal?
    @State private var merge:[String:String]=[:]
    @State private var message:String?
    @State private var confirmSend=false
    @State private var successNotice:String?
    @State private var applied=false
    @State private var showFullReview=true
    @State private var savedReview:AISavedDialogueReview?
    @State private var resumeAvailable=false
    @State private var confirmDiscard=false
    @State private var discardAndExit=false
    @State private var exitOnOK=false
    @State private var applyBlocked=false
    @State private var addingPerson=false
    @State private var newPersonName=""
    @State private var pickerMessage:String?
    @State private var aliasCandidate:AIPersonProposal?
    @State private var aliasSearch=""
    @State private var choosingVoice:AIPersonProposal?
    @State private var audition=SpeakerAuditionSession()
    @State private var auditioningID:String?
    private let reviews:AIDialogueReviewStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var width
    @Environment(\.sizeCategory) private var textSize
    private var chosen:Set<String>{mode == .people ? Set(merge.filter{entry in !entry.value.isEmpty && (entry.value.hasPrefix("voice:") || (session.result?.people.first{$0.id==entry.key}).map{candidate in AIPersonMatching.exact(candidate.name,in:snapshot?.people ?? []).count != 1} == true)}.keys) : reviewDraft.selected}
    private var row:AIConnectionRecord?{store.records.first{$0.id.uuidString==selectedConnection}}
    private var destination:String{if row?.provider == .privateCloudCompute{return "Apple Private Cloud Compute"};return row?.provider == .chatGPT ? "ChatGPT" : (row?.baseURL ?? NSLocalizedString("IrodoriL10n_Not_selected", value: "Not selected", comment: "Irodori and AI interface"))}
    init(novelID:String,chapter:Int,mode:AIAnalysisMode,onFinished:(()->Void)?=nil,addPerson:((String)throws->AIAnalysisPerson)?=nil,reviews:AIDialogueReviewStore?=nil,store:AIConnectionStore?=nil,chatGPT:AIChatGPTConnection?=nil,compatible:AICompatibleConnection?=nil,audition:SpeakerAuditionSession?=nil,failurePresentation:AIAnalysisFailurePresentation = .modal,onChoosePage:(()->Void)?=nil,integratedDialogue:Bool=false,legacyReviewOnly:Bool=false,onBatch:(()->Void)?=nil,load:@escaping(Int)throws->AIAnalysisSnapshot,apply:@escaping(AIAnalysisSnapshot,AIAnalysisResult,Set<String>,[String:String])throws->AIAnalysisApplySummary) {
        self.onBatch=onBatch
        self.integratedDialogue=integratedDialogue;self.legacyReviewOnly=legacyReviewOnly;self.onChoosePage=onChoosePage;self.failurePresentation=failurePresentation;self.onFinished=onFinished;self.addPerson=addPerson;self.reviews=reviews ?? AIDialogueReviewStore();self.novelID=novelID;initialChapter=chapter;self.mode=mode;self.store=store ?? AIConnectionEnvironment.shared.store;self.chatGPT=chatGPT ?? AIConnectionEnvironment.shared.connection;self.compatible=compatible ?? AIConnectionEnvironment.shared.compatible;self.load=load;self.apply=apply;_audition=State(initialValue:audition ?? SpeakerAuditionSession())
    }
    var body:some View {
        Group {
            if mode == .dialogue, !integratedDialogue, showFullReview, let result = session.result, let snapshot {
                VStack(spacing:10) {
                    HStack{Text(String(format: NSLocalizedString("IrodoriL10n_Accepted_unresolved", value: "Accepted: %@ / %@; unresolved: %@", comment: "Irodori and AI interface"), String(describing: snapshot.reviewProgress(selected:reviewDraft.selected).accepted), String(describing: result.quotes.count), String(describing: snapshot.reviewProgress(selected:reviewDraft.selected).unresolved))).font(.footnote);Spacer();Button(NSLocalizedString("IrodoriL10n_Connection_and_sending_settings", value: "Connection and sending settings", comment: "Irodori and AI interface")){showFullReview=false}}.font(.footnote)
                        .padding(.horizontal)
                    Text(NSLocalizedString("IrodoriL10n_Unresolved_neither_saved_nor_accepted_including_unknown_suggestions", value: "Unresolved: neither saved nor accepted (including unknown suggestions)", comment: "Irodori and AI interface")).font(.caption).foregroundStyle(.secondary)
                    if let review=try? AIQuoteReviewDocument(snapshot:snapshot,proposals:reviewDraft.effective(result.quotes),selected:reviewDraft.selected,correctedIDs:Set(reviewDraft.corrections.keys)) {
                        AIQuoteReviewText(document:review,novelID:snapshot.novelID,personKeys:Set(snapshot.people.map{"person:"+$0.id}),disabled:applied,toggle:{id in updateDraft { $0.toggle(id,document:review) }},edit:{id in do{try refreshReviewPeople();correctingQuote=result.quotes.first{$0.id==id}}catch{message=NSLocalizedString("IrodoriL10n_The_characters_or_text_changed_Speaker_changes_are_on_hold", value: "The characters or text changed. Speaker changes are on hold.", comment: "Irodori and AI interface")}})
                    } else {Text(NSLocalizedString("IrodoriL10n_The_suggestion_s_text_range_does_not_match_Run_the_analysis_again_wi", value: "The suggestion's text range does not match. Run the analysis again without applying it.", comment: "Irodori and AI interface"))}
                    if let message,!applied{Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal).accessibilityIdentifier("AIAnalysisMessage")}
                    applyButton.padding().frame(maxWidth:.infinity).background(Color(uiColor:.secondarySystemBackground))
                }
            } else {configurationList}
        }.safeAreaInset(edge:.top) {if session.running {Text(NSLocalizedString("IrodoriL10n_Keep_this_screen_open_until_completion_Auto_Lock_is_prevented_during", value: "Keep this screen open until completion. Auto-Lock is prevented during processing. Locking manually or switching apps cancels the operation.", comment: "Irodori and AI interface")).font(.footnote).accessibilityHidden(true).padding().frame(maxWidth:.infinity,alignment:.leading).background(Color(uiColor:.systemBackground))}}
        .navigationTitle(mode == .people ? NSLocalizedString("IrodoriL10n_Build_character_dictionary_with_AI", value: "Build character dictionary with AI", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Infer_dialogue_speakers_with_AI", value: "Infer dialogue speakers with AI", comment: "Irodori and AI interface"))
            .onAppear {
                if snapshot==nil {prepare(initialChapter)}
                if !session.running && session.result==nil {checkSavedReview()}
                if selectedConnection.isEmpty {let last=UserDefaults.standard.string(forKey:"AIAnalysis.lastConnection.v1") ?? "";selectedConnection=store.records.contains{$0.id.uuidString==last} ? last : store.records.first?.id.uuidString ?? ""}
            }
            .onChange(of:session.result){_ in showFullReview=true}
            .onDisappear {audition.stop();if session.running{session.cancel()}}
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)){_ in audition.stop();session.becameInactive()}
            .sheet(isPresented:Binding(get:{session.running || (failurePresentation == .modal && session.failure != nil && session.failure?.id != dismissedFailureID)},set:{if !$0 {if session.running{session.cancel()}else{dismissedFailureID=session.failure?.id}}}),onDismiss:{
                if returnToSource {
                    returnToSource=false
                    if let onChoosePage {onChoosePage()} else {dismiss()}
                } else if integratedDialogue,session.result != nil {
                    onFinished?()
                }
            }) {
                if session.running {
                    AIAnalysisProgressModal(progress:session.progress,notice:NSLocalizedString("IrodoriL10n_Keep_this_screen_open_until_completion_Auto_Lock_is_prevented_but_lo", value:"Keep this screen open until completion. Auto-Lock is prevented, but locking manually or switching apps cancels the operation.",comment:"Irodori and AI interface"),cancelLabel:NSLocalizedString("IrodoriL10n_Cancel",value:"Cancel",comment:"Irodori and AI interface"),capacity:session.capacity,cancel:session.cancel)
                } else if let failure=session.failure {
                    NavigationStack {
                        List {
                            Section {
                                Text(failure.title).font(.title2).accessibilityAddTraits(.isHeader).accessibilityIdentifier("AIAnalysisFailureTitle")
                                Text(failure.explanation).accessibilityIdentifier("AIAnalysisFailureExplanation")
                                Text(failure.guidance).accessibilityIdentifier("AIAnalysisFailureGuidance")
                            }
                            if failure.quotaReached {Section {
                                if let date=failure.resetDate {Text(NSLocalizedString("IrodoriL10n_Estimated_availability", value: "Estimated availability: ", comment: "Irodori and AI interface")+date.formatted(date:.abbreviated,time:.shortened)).accessibilityIdentifier("AIAnalysisFailureResetDate")}
                                else {Text(NSLocalizedString("IrodoriL10n_No_reset_time_was_provided", value: "No reset time was provided.", comment: "Irodori and AI interface")).accessibilityIdentifier("AIAnalysisFailureResetUnknown")}
                            }}
                            Section {
                                if failure.recovery == .source {Button(NSLocalizedString("IrodoriL10n_Return_to_text_and_choose_a_page", value: "Return to text and choose a page", comment: "Irodori and AI interface")){returnToSource=true;dismissedFailureID=failure.id}.accessibilityIdentifier("AIAnalysisFailureSource")}
                                if failure.recovery == .settings {NavigationLink(NSLocalizedString("IrodoriL10n_Review_connection_settings", value: "Review connection settings", comment: "Irodori and AI interface")){AIConnectionSettingsView(store:store,connection:chatGPT,compatible:compatible)}.accessibilityIdentifier("AIAnalysisFailureSettings")}
                                NavigationLink(NSLocalizedString("IrodoriL10n_Saved_failure_logs", value: "Saved failure logs", comment: "Irodori and AI interface")){AIAnalysisFailureLogView(failure:failure)}.accessibilityIdentifier("AIAnalysisFailureDiagnostics")
                            }
                            Section {Text(AIAnalysisFailure.usageNotice).font(.footnote)}
                        }.navigationTitle(NSLocalizedString("IrodoriL10n_Analysis_failed", value: "Analysis failed", comment: "Irodori and AI interface")).navigationBarTitleDisplayMode(.inline)
                            .toolbar{ToolbarItem(placement:.confirmationAction){Button(NSLocalizedString("IrodoriL10n_Close", value: "Close", comment: "Irodori and AI interface")){dismissedFailureID=failure.id}.accessibilityIdentifier("AIAnalysisFailureClose")}}
                            .accessibilityIdentifier("AIAnalysisFailureModal")
                    }
                }
            }
            .sheet(item:$choosingVoice) {candidate in
                AIPersonVoicePicker(name:candidate.name,selectedID:candidate.selectedVoice?.speakerID,onChoose:{id in
                    do{try setPersonVoice(candidate.id,speakerID:id);choosingVoice=nil}catch{choosingVoice=nil;message=error.localizedDescription}
                },onCancel:{choosingVoice=nil})
            }
            .sheet(item:$correctingQuote) {quote in
                NavigationStack {
                    List {
                        if let snapshot,let original=session.result?.quotes.first(where:{$0.id==quote.id}) {
                            if addPerson != nil {Button(NSLocalizedString("IrodoriL10n_Add_character", value: "Add character…", comment: "Irodori and AI interface")){newPersonName="";addingPerson=true}.accessibilityIdentifier("AIReviewAddPerson")}
                            if let pickerMessage{Text(pickerMessage).font(.footnote)}
                            Text(NSLocalizedString("IrodoriL10n_AI_suggestion", value: "AI suggestion: ", comment: "Irodori and AI interface")+(original.personID.flatMap{id in snapshot.people.first{$0.id==id}?.name} ?? NSLocalizedString("IrodoriL10n_Unknown", value: "Unknown", comment: "Irodori and AI interface"))).font(.footnote)
                            Text(NSLocalizedString("IrodoriL10n_Corrections_are_saved_as_a_draft_on_this_device_Character_assignment", value: "Corrections are saved as a draft on this device. Character assignments are applied at the end.", comment: "Irodori and AI interface")).font(.footnote)
                            ForEach(snapshot.people.sorted{$0.name == $1.name ? $0.id < $1.id : $0.name < $1.name},id:\.id){person in
                                Button {
                                    do {
                                        let current=try load(snapshot.chapter)
                                        _ = try snapshot.includingAddedPeople(from:current)
                                        try updateDraftThrowing {try $0.correct(quoteID:quote.id,personID:person.id,snapshot:current)};correctingQuote=nil
                                    } catch {message=AIChatGPTConnection.errorMessage(error);correctingQuote=nil}
                                } label:{VStack(alignment:.leading){Text(personLabel(person,snapshot:snapshot));if !person.aliases.isEmpty{Text(person.aliases.joined(separator:NSLocalizedString("IrodoriL10n_Text", value: " · ", comment: "Irodori and AI interface"))).font(.caption).foregroundStyle(.secondary)}}}
                                .accessibilityIdentifier("AIReviewPerson-"+person.id)
                            }
                        }
                    }.alert(NSLocalizedString("IrodoriL10n_Add_character_8571bd", value: "Add character", comment: "Irodori and AI interface"),isPresented:$addingPerson) {
                        TextField(NSLocalizedString("IrodoriL10n_Character_name", value: "Character name", comment: "Irodori and AI interface"),text:$newPersonName).accessibilityIdentifier("AIReviewNewPersonName")
                        Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){}
                        Button(NSLocalizedString("IrodoriL10n_Add_to_character_dictionary", value: "Add to character dictionary", comment: "Irodori and AI interface")) {
                            do {
                                guard let addPerson else{throw AIAnalysisError.stale}
                                _ = try addPerson(newPersonName);try refreshReviewPeople()
                                pickerMessage=NSLocalizedString("IrodoriL10n_Added_to_the_character_dictionary_Select_the_character_to_propose_a", value: "Added to the character dictionary. Select the character to propose a correction for this dialogue. Assignments are applied at the end.", comment: "Irodori and AI interface")
                            } catch {pickerMessage=NSLocalizedString("IrodoriL10n_Could_not_add_the_character_or_save_the_draft", value: "Could not add the character or save the draft.", comment: "Irodori and AI interface")}
                        }
                    } message:{Text(NSLocalizedString("IrodoriL10n_Characters_are_saved_to_the_dictionary_immediately_Dialogue_assignme", value: "Characters are saved to the dictionary immediately. Dialogue assignments do not change until you apply them at the end.", comment: "Irodori and AI interface"))}
                    .navigationTitle(NSLocalizedString("IrodoriL10n_Change_speaker_for_this_dialogue", value: "Change speaker for this dialogue", comment: "Irodori and AI interface")).navigationBarTitleDisplayMode(.inline)
                        .toolbar{ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){correctingQuote=nil}}}
                }
            }
            .sheet(item:$aliasCandidate) {candidate in
                NavigationStack {
                    List {
                        Text(String(format: NSLocalizedString("AIAnalysis_AliasTargetSummary", value: "Choose a character for alias “%1$@”. Current: %2$@", comment: "Irodori and AI interface"), candidate.name, snapshot?.people.first{$0.id==merge[candidate.id]}?.name ?? NSLocalizedString("IrodoriL10n_Not_selected", value: "Not selected", comment: ""))).font(.footnote)
                        if let snapshot {
                            ForEach(AIPersonMatching.sorted(snapshot.people).filter{aliasSearch.isEmpty || $0.name.localizedStandardContains(aliasSearch) || $0.aliases.contains(where:{$0.localizedStandardContains(aliasSearch)})},id:\.id) {person in
                                Button {updateMerge(candidate.id,person.id);aliasCandidate=nil} label:{HStack {Text(personLabel(person,snapshot:snapshot));Spacer();if merge[candidate.id]==person.id{Image(systemName:"checkmark").accessibilityLabel(NSLocalizedString("IrodoriL10n_Current_selection", value: "Current selection", comment: "Irodori and AI interface"))}}.contentShape(Rectangle())}.accessibilityIdentifier("AIAliasTarget-"+person.id)
                            }
                        }
                    }.searchable(text:$aliasSearch,prompt:NSLocalizedString("IrodoriL10n_Search_character_names_and_aliases", value: "Search character names and aliases", comment: "Irodori and AI interface")).navigationTitle(NSLocalizedString("IrodoriL10n_Character_for_alias", value: "Character for alias", comment: "Irodori and AI interface"))
                        .toolbar{ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){aliasCandidate=nil}}}
                }
            }
            .alert(NSLocalizedString("IrodoriL10n_Discard_previous_analysis_results", value: "Discard previous analysis results?", comment: "Irodori and AI interface"),isPresented:$confirmDiscard){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Discard", value: "Discard", comment: "Irodori and AI interface"),role:.destructive){discardReview()}} message:{Text(NSLocalizedString("IrodoriL10n_Saved_AI_results_selections_and_corrections_will_be_deleted_Existing", value: "Saved AI results, selections, and corrections will be deleted. Existing assignments will not change.", comment: "Irodori and AI interface"))}
            .alert(NSLocalizedString("IrodoriL10n_Saved", value: "Saved", comment: "Irodori and AI interface"),isPresented:Binding(get:{successNotice != nil},set:{if !$0{successNotice=nil}})){Button("OK",role:.cancel){successNotice=nil;if exitOnOK{finishReview()}}} message:{Text(successNotice ?? "")}
            .alert(NSLocalizedString("IrodoriL10n_Send_this_information_to_AI", value: "Send this information to AI?", comment: "Irodori and AI interface"),isPresented:$confirmSend) {
                Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){}
                Button(NSLocalizedString("IrodoriL10n_Send_and_analyze", value: "Send and analyze", comment: "Irodori and AI interface")) {start()}
            } message:{Text(String(format: NSLocalizedString("IrodoriL10n_Destination_1_nThe_existing_character_dictionary_and_text_of_page_4", value: "Destination: %1$@\\nThe existing character dictionary and text of page %4$@ will be sent to %2$@ / %3$@.", comment: "Irodori and AI interface"), String(describing: destination), String(describing: row?.name ?? NSLocalizedString("IrodoriL10n_Not_selected", value: "Not selected", comment: "Irodori and AI interface")), String(describing: row?.modelID ?? ""), String(describing: snapshot?.chapter ?? initialChapter)))}
    }
    private var configurationList:some View {
        List {
            if let onBatch {Button(NSLocalizedString("AIBatch_Title",value:"Analyze consecutive pages…",comment:""),action:onBatch).disabled(session.running).accessibilityIdentifier("AIBatchOpen")}
            if resumeAvailable {
                Section(NSLocalizedString("IrodoriL10n_Saved_analysis_results", value: "Saved analysis results", comment: "Irodori and AI interface")) {
                    Text(NSLocalizedString("IrodoriL10n_Previous_AI_results_and_edits_are_saved_Resume_them_or_discard_them", value: "Previous AI results and edits are saved. Resume them, or discard them to start a new analysis.", comment: "Irodori and AI interface")).font(.footnote)
                    Button(NSLocalizedString("IrodoriL10n_Resume", value: "Resume", comment: "Irodori and AI interface")){resumeReview()}.accessibilityIdentifier("AIReviewResume")
                    Button(NSLocalizedString("IrodoriL10n_Discard_previous_analysis_results_0998b7", value: "Discard previous analysis results", comment: "Irodori and AI interface"),role:.destructive){discardAndExit=false;confirmDiscard=true}
                }
            }
            Section(NSLocalizedString("IrodoriL10n_Information_to_send", value: "Information to send", comment: "Irodori and AI interface")) {
                if let snapshot{Text(AIAnalysisDisclosure.summary(snapshot,mode:mode)).font(.footnote).accessibilityIdentifier("AIAnalysisScope")}
                if mode == .people {
                    Button(NSLocalizedString("IrodoriL10n_Expand_the_dictionary_using_the_first_page", value: "Expand the dictionary using the first page…", comment: "Irodori and AI interface")){prepare(1)}.disabled(session.running).accessibilityIdentifier("AIAnalysisFirstPage")
                    if snapshot?.chapter != initialChapter {Button(NSLocalizedString("IrodoriL10n_Return_to_original_page", value: "Return to original page", comment: "Irodori and AI interface")){prepare(initialChapter)}.disabled(session.running)}
                }
            }
            Section(NSLocalizedString("IrodoriL10n_AI_to_use", value: "AI to use", comment: "Irodori and AI interface")) {
                if store.records.isEmpty {Text(NSLocalizedString("IrodoriL10n_No_connections_Add_a_connection_first", value: "No connections. Add a connection first.", comment: "Irodori and AI interface"))}
                Picker(NSLocalizedString("IrodoriL10n_Connection", value: "Connection", comment: "Irodori and AI interface"),selection:$selectedConnection) {
                    Text(NSLocalizedString("IrodoriL10n_Not_selected", value: "Not selected", comment: "Irodori and AI interface")).tag("")
                    ForEach(store.records){Text($0.name).tag($0.id.uuidString)}
                }.disabled(session.running).accessibilityIdentifier("AIAnalysisConnection")
                TabSafeNavigationLink(NSLocalizedString("IrodoriL10n_AI_connection_settings", value: "AI connection settings", comment: "Irodori and AI interface")){
                    AIConnectionSettingsView(store:store,connection:chatGPT,compatible:compatible)
                }.disabled(session.running).accessibilityIdentifier("AIAnalysisConnectionSettings")
                if mode == .people {
                    TabSafeNavigationLink(NSLocalizedString("IrodoriL10n_Choose_speech_settings_AI_may_assign", value: "Choose speech settings AI may assign", comment: "Irodori and AI interface")){AIVoiceCandidateScreen()}.disabled(session.running)
                    Text(snapshot?.voiceCandidates.isEmpty != false ? NSLocalizedString("IrodoriL10n_No_voice_candidates_Only_characters_will_be_extracted_no_voices_will", value: "No voice candidates. Only characters will be extracted; no voices will be recommended. After choosing candidates, reopen this screen.", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_The_four_attributes_and_candidate_IDs_of_allowed_speech_settings_wil", value: "The four attributes and candidate IDs of allowed speech settings will be sent. Speech setting names are not sent.", comment: "Irodori and AI interface")).font(.footnote)
                }
                if mode == .dialogue,let unavailable=snapshot?.dialogueUnavailableMessage{Text(unavailable).font(.footnote).accessibilityIdentifier("AIAnalysisAllAssigned")}
                Button(NSLocalizedString("IrodoriL10n_Ask_AI_to_analyze", value: "Ask AI to analyze…", comment: "Irodori and AI interface")){confirmSend=true}.disabled(legacyReviewOnly || session.running || resumeAvailable || row?.modelID.isEmpty != false || snapshot==nil || (mode == .dialogue && snapshot?.dialogueUnavailableMessage != nil)).accessibilityIdentifier("AIAnalysisStart")
                if resumeAvailable{Text(NSLocalizedString("IrodoriL10n_Before_starting_a_new_analysis_discard_the_previous_results_at_the_t", value: "Before starting a new analysis, discard the previous results at the top of this screen.", comment: "Irodori and AI interface")).font(.footnote).accessibilityIdentifier("AIAnalysisDiscardBeforeNew")}
            }
            if session.running {Section {ProgressView();Text(session.progress)}}
            else if !session.progress.isEmpty {Text(session.progress).font(.footnote)}
            if integratedDialogue,session.result != nil,!session.running {
                Button(NSLocalizedString("Dialogue_ShowAICandidates",value:"Return to dialogue",comment:"")) {onFinished?()}.accessibilityIdentifier("AIAnalysisReturnToDialogue")
            }
            if !integratedDialogue,let result=session.result,let snapshot {
                Section(NSLocalizedString("IrodoriL10n_Review_and_select", value: "Review and select", comment: "Irodori and AI interface")) {
                    if mode == .people {
                        if result.people.isEmpty{Text(NSLocalizedString("IrodoriL10n_No_character_candidates_were_found", value: "No character candidates were found.", comment: "Irodori and AI interface")).accessibilityIdentifier("AIAnalysisNoPeople")}
                        ForEach(result.people) { candidate in
                            VStack(alignment:.leading,spacing:8) {
                                if width == .regular && !textSize.isAccessibilityCategory {
                                    HStack(alignment:.top) {personHeading(candidate,snapshot:snapshot);Spacer(minLength:16);personAction(candidate,snapshot:snapshot)}
                                } else {personHeading(candidate,snapshot:snapshot);personAction(candidate,snapshot:snapshot)}
                                if AIPersonMatching.exact(candidate.name,in:snapshot.people).count != 1 || voiceOnlyPerson(candidate,snapshot:snapshot) != nil {
                                    personVoiceRow(candidate,snapshot:snapshot)
                                }
                            }.padding(.vertical,4).accessibilityElement(children:.contain).accessibilityIdentifier("AIPerson-"+candidate.id)
                        }
                    } else {
                        Button(String(format: NSLocalizedString("IrodoriL10n_Review_suggestions_alongside_the_text", value: "Review suggestions alongside the text (%@)", comment: "Irodori and AI interface"), String(describing: result.quotes.count))){showFullReview=true}.accessibilityIdentifier("AIReviewOpen")
                    }
                    applyButton
                }
            }
            if let message=message ?? session.message {Section{Text(message).foregroundStyle(.secondary).accessibilityIdentifier("AIAnalysisMessage")}}
            if let failure=session.failure {Section {
                if failurePresentation == .modal {Button(NSLocalizedString("IrodoriL10n_Open_failure_guidance", value: "Open failure guidance", comment: "Irodori and AI interface")){dismissedFailureID=nil}.accessibilityIdentifier("AIAnalysisFailureReopen")}
                TabSafeNavigationLink(NSLocalizedString("IrodoriL10n_Saved_failure_logs", value: "Saved failure logs", comment: "Irodori and AI interface")){AIAnalysisFailureLogView(failure:failure)}.accessibilityIdentifier("AIAnalysisFailureInlineDiagnostics")
            }}
        }
    }
    private var applyButton:some View {
        VStack(spacing:12) {
        Button(mode == .dialogue && showFullReview ? (applied ? String(format: NSLocalizedString("IrodoriL10n_Saved_db6638", value: "Saved (%@)", comment: "Irodori and AI interface"), String(describing: chosen.count)) : String(format: NSLocalizedString("IrodoriL10n_Save_accepted_assignments", value: "Save accepted assignments (%@)", comment: "Irodori and AI interface"), String(describing: chosen.count))) : String(format: NSLocalizedString("IrodoriL10n_Apply_selected_suggestions", value: "Apply selected suggestions (%@)", comment: "Irodori and AI interface"), String(describing: chosen.count))) {
            do {
                guard !applied,!applyBlocked,let snapshot,let result=session.result else{return}
                guard let row,session.connectionIdentity==row.analysisIdentity else{throw AIAnalysisError.stale}
                var effective=AIAnalysisResult(people:result.people,quotes:reviewDraft.effective(result.quotes))
                if mode == .dialogue {
                    guard var saved=savedReview else{throw AIConnectionError.storage_failed}
                    if saved.result.assignmentIDs.isEmpty {saved.result.assignmentIDs=Dictionary(uniqueKeysWithValues:chosen.map{($0,UUID().uuidString)})}
                    guard Set(saved.result.assignmentIDs.keys)==chosen else{throw AIAnalysisError.stale}
                    try reviews.save(saved);savedReview=saved;effective.assignmentIDs=saved.result.assignmentIDs
                }
                if mode == .people {
                    guard var saved=savedReview else{throw AIConnectionError.storage_failed}
                    if saved.result.peoplePlan==nil {saved.result.peoplePlan=try AIAnalysisRealmStore.peoplePlan(snapshot:snapshot,proposals:result.people,selected:chosen,mergeTargets:merge)}
                    try reviews.save(saved);savedReview=saved;effective.peoplePlan=saved.result.peoplePlan
                }
                let count=try apply(snapshot,effective,chosen,merge.mapValues{$0 == "new" ? "" : $0});applied=true
                do{try reviews.discard(snapshot.novelID,snapshot.chapter,mode:mode);savedReview=nil;resumeAvailable=false}catch{message=NSLocalizedString("IrodoriL10n_Assignments_were_saved_but_draft_cleanup_failed_Resuming_will_not_ad", value: "Assignments were saved, but draft cleanup failed. Resuming will not add duplicate assignments.", comment: "Irodori and AI interface");successNotice=message;return}
                let notice=AIAnalysisApplyNotice.text(mode:mode,summary:count);message=notice;exitOnOK=true;successNotice=notice
            } catch {message=AIChatGPTConnection.errorMessage(error)}
        }.disabled(chosen.isEmpty || applied || applyBlocked).accessibilityIdentifier("AIAnalysisApply")
        if mode == .people,chosen.isEmpty,!applied,session.result != nil {
            Button(NSLocalizedString("IrodoriL10n_Discard_results_and_exit", value: "Discard results and exit", comment: "Irodori and AI interface"),role:.destructive){discardAndExit=true;confirmDiscard=true}.accessibilityIdentifier("AIDiscardAndFinish")
        }
        }
    }
    private func personVoiceRow(_ candidate:AIPersonProposal,snapshot:AIAnalysisSnapshot)->some View {
        VStack(alignment:.leading,spacing:6) {
            if let action=merge[candidate.id],!action.isEmpty,action != "new",!action.hasPrefix("voice:") {
                Text(NSLocalizedString("IrodoriL10n_Keep_the_voice_assigned_to_the_character_receiving_this_alias", value: "Keep the voice assigned to the character receiving this alias.", comment: "Irodori and AI interface")).font(.caption).foregroundStyle(.secondary)
            } else {
                Text((candidate.voiceManuallySelected==true ? NSLocalizedString("IrodoriL10n_Selected_voice", value: "Selected voice: ", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_Recommended_voice", value: "Recommended voice: ", comment: "Irodori and AI interface"))+(candidate.selectedVoice?.title ?? NSLocalizedString("IrodoriL10n_None", value: "None", comment: "Irodori and AI interface"))).font(.subheadline).accessibilityIdentifier("AIPersonVoice-"+candidate.id)
                if let voice=candidate.selectedVoice,(session.result?.people.filter({$0.selectedVoice?.id==voice.id}).count ?? 0) > 1 {Text(NSLocalizedString("IrodoriL10n_The_same_speech_setting_is_also_recommended_for_other_character_cand", value: "The same speech setting is also recommended for other character candidates.", comment: "Irodori and AI interface")).font(.caption).foregroundStyle(.secondary)}
                HStack {
                    Button(auditioningID==candidate.id ? NSLocalizedString("IrodoriL10n_Stop", value: "Stop", comment: "Irodori and AI interface"):NSLocalizedString("IrodoriL10n_Preview", value: "Preview", comment: "Irodori and AI interface")) {
                        guard let voice=candidate.selectedVoice else{return}
                        do {
                            let setting:SpeakerSetting=try RealmUtil.RealmBlock{realm -> Result<SpeakerSetting,Error> in Result {
                                guard let current=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:voice.speakerID),!current.isDeleted,
                                      SpeakerAICandidate(current).revision==voice.revision,SpeakerAIProfile.unavailableReason(current,realm:realm)==nil else{throw AIAnalysisError.stale}
                                return SpeakerSetting(from:current)
                            }}.get()
                            audition.changed={auditioningID=audition.activeID}
                            audition.toggle(id:candidate.id,voice:setting,text:NSLocalizedString("IrodoriL10n_Hello_The_weather_is_lovely_today_Let_s_have_a_relaxing_conversation", value: "Hello. The weather is lovely today. Let's have a relaxing conversation.", comment: "Irodori and AI interface"))
                        }catch{message=error.localizedDescription}
                    }.disabled(candidate.selectedVoice==nil || (auditioningID != nil && auditioningID != candidate.id)).accessibilityIdentifier("AIPersonAudition-"+candidate.id)
                    Button(NSLocalizedString("IrodoriL10n_Choose_another_speech_setting", value: "Choose another speech setting…", comment: "Irodori and AI interface")){audition.stop();choosingVoice=candidate}.accessibilityIdentifier("AIPersonChooseVoice-"+candidate.id)
                }.buttonStyle(.bordered).disabled(applied)
                Text(NSLocalizedString("IrodoriL10n_Used_when_saved_as_a_new_character_or_when_only_the_voice_recommenda", value: "Used when saved as a new character or when only the voice recommendation is accepted.", comment: "Irodori and AI interface")).font(.caption2).foregroundStyle(.secondary)
            }
            if !snapshot.voiceCandidates.isEmpty || candidate.selectedVoice != nil {
                Text(NSLocalizedString("AIVoice_Reason",value:"Recommendation reason: ",comment:"")+candidate.displayVoiceReason).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("AIPersonVoiceReason-"+candidate.id)
                if let voice=displayVoice(candidate,snapshot:snapshot),!voice.profile.isEmpty {
                    Text(NSLocalizedString("AIVoice_Attributes",value:"Voice attributes: ",comment:"")+([SpeakerGenderImpression(rawValue:voice.profile.gender)?.title ?? ""]+Array(voice.profile.values.dropFirst())).filter{!$0.isEmpty}.joined(separator:" · ")).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("AIPersonVoiceAttributes-"+candidate.id)
                }
            }
        }
    }
    private func displayVoice(_ candidate:AIPersonProposal,snapshot:AIAnalysisSnapshot)->SpeakerAICandidate? {
        if let target=merge[candidate.id],let existing=snapshot.people.first(where:{$0.id==target}) {
            guard !existing.speakerID.isEmpty else{return nil}
            if let voice=snapshot.voiceCandidates.first(where:{$0.speakerID==existing.speakerID}) {return voice}
            return RealmUtil.RealmBlock {realm in RealmSpeakerSetting.SearchFromWith(realm:realm,name:existing.speakerID).map{SpeakerAICandidate($0,realm:realm)}}
        }
        return candidate.selectedVoice
    }
    private func setPersonVoice(_ id:String,speakerID:String?)throws {
        guard var saved=savedReview,saved.result.peoplePlan==nil,let index=saved.result.people.firstIndex(where:{$0.id==id}) else{throw AIAnalysisError.stale}
        let voice:SpeakerAICandidate?=try speakerID.map{target in try RealmUtil.RealmBlock{realm -> Result<SpeakerAICandidate,Error> in Result {
            guard let value=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:target),!value.isDeleted,SpeakerAIProfile.unavailableReason(value,realm:realm)==nil else{throw AIAnalysisError.stale}
            return SpeakerAICandidate(value,realm:realm)
        }}.get()}
        saved.result.people[index].selectedVoice=voice;saved.result.people[index].voiceManuallySelected=true
        if voice==nil,saved.mergeTargets?[id]?.hasPrefix("voice:")==true{saved.mergeTargets?[id]=""}
        try reviews.save(saved);savedReview=saved;merge=saved.mergeTargets ?? merge;session.replaceCompletedResult(saved.result)
    }
    private func personHeading(_ candidate:AIPersonProposal,snapshot:AIAnalysisSnapshot)->some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {if let style=candidate.avatarStyle,let icon=ManualDialogueAvatar.image(personID:candidate.id,style:style){Image(uiImage:icon).resizable().frame(width:40,height:40).accessibilityHidden(true)};Text(candidate.name).font(.headline).fixedSize(horizontal:false,vertical:true)}
            Text(NSLocalizedString("IrodoriL10n_Evidence", value: "Evidence: ", comment: "Irodori and AI interface")+candidate.evidence).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if AIPersonMatching.exact(candidate.name,in:snapshot.people).count>1 {
                Text(NSLocalizedString("IrodoriL10n_Multiple_characters_share_this_name_Review_the_target_character_it_w", value: "Multiple characters share this name. Review the target character; it will not be selected automatically.", comment: "Irodori and AI interface")).font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private func personLabel(_ person:AIAnalysisPerson,snapshot:AIAnalysisSnapshot)->String {
        snapshot.people.filter{$0.name==person.name}.count > 1 ? person.name+"（"+String(person.id.prefix(8))+"）" : person.name
    }
    private func voiceOnlyPerson(_ candidate:AIPersonProposal,snapshot:AIAnalysisSnapshot)->AIAnalysisPerson? {
        let found=AIPersonMatching.exact(candidate.name,in:snapshot.people)
        guard found.count==1 else{return nil}
        return RealmUtil.RealmBlock{AIAnalysisRealmStore.hasValidSpeechSetting(found[0].speakerID,realm:$0) ? nil:found[0]}
    }
    private func personAction(_ candidate:AIPersonProposal,snapshot:AIAnalysisSnapshot)->some View {
        let value=merge[candidate.id] ?? ""
        let exact=AIPersonMatching.exact(candidate.name,in:snapshot.people)
        let label=value.hasPrefix("voice:") ? NSLocalizedString("IrodoriL10n_Accept_voice_only", value: "Accept voice only: ", comment: "Irodori and AI interface")+(exact.first?.name ?? "") : exact.count==1 ? NSLocalizedString("IrodoriL10n_Registered", value: "Registered: ", comment: "Irodori and AI interface")+personLabel(exact[0],snapshot:snapshot) : value.isEmpty ? NSLocalizedString("IrodoriL10n_Reject", value: "Reject", comment: "Irodori and AI interface") : value == "new" ? NSLocalizedString("IrodoriL10n_Add_as_a_new_character", value: "Add as a new character", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Register_as_alias_of", value: "Register as alias of: ", comment: "Irodori and AI interface")+(snapshot.people.first{$0.id==value}.map{personLabel($0,snapshot:snapshot)} ?? NSLocalizedString("IrodoriL10n_Deleted_character", value: "Deleted character", comment: "Irodori and AI interface"))
        return Group {
            if let person=voiceOnlyPerson(candidate,snapshot:snapshot) {Menu {
                Button(NSLocalizedString("IrodoriL10n_Reject", value: "Reject", comment: "Irodori and AI interface")){updateMerge(candidate.id,"")}
                Button(NSLocalizedString("IrodoriL10n_Accept_only_this_character_s_voice", value: "Accept only this character's voice", comment: "Irodori and AI interface")){updateMerge(candidate.id,"voice:"+person.id)}.disabled(candidate.selectedVoice==nil)
            } label:{Text(label)}.disabled(applied).accessibilityIdentifier("AIPersonAction-"+candidate.id)
            } else if exact.count==1 {Text(label).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.trailing).frame(maxWidth:.infinity,alignment:.trailing).accessibilityIdentifier("AIPersonRegistered-"+candidate.id)}
            else {Menu {
            Button(NSLocalizedString("IrodoriL10n_Reject", value: "Reject", comment: "Irodori and AI interface")){updateMerge(candidate.id,"")}
            Button(NSLocalizedString("IrodoriL10n_Add_as_a_new_character", value: "Add as a new character", comment: "Irodori and AI interface")){updateMerge(candidate.id,"new")}.disabled(exact.count==1)
            Button(NSLocalizedString("IrodoriL10n_Register_as_an_existing_character_s_alias", value: "Register as an existing character's alias…", comment: "Irodori and AI interface")){aliasSearch="";DispatchQueue.main.async{aliasCandidate=candidate}}.disabled(exact.count==1)
        } label:{Text(label).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)}
            .disabled(applied).accessibilityLabel(candidate.name+NSLocalizedString("IrodoriL10n_action", value: " — action", comment: "Irodori and AI interface")).accessibilityValue(label).accessibilityIdentifier("AIPersonAction-"+candidate.id)
            }
        }
    }
    private func finishReview(){if let onFinished{onFinished()}else{dismiss()}}
    private func updateMerge(_ id:String,_ target:String) {
        do {
            guard var saved=savedReview,saved.result.peoplePlan==nil else{throw AIAnalysisError.stale}
            var next=merge;next[id]=target;saved.mergeTargets=next
            try reviews.save(saved);savedReview=saved;merge=next
        } catch {
            message=NSLocalizedString("IrodoriL10n_Could_not_save_the_draft_The_latest_change_was_not_applied", value: "Could not save the draft. The latest change was not applied.", comment: "Irodori and AI interface")
            AppInformationLogger.AddLog(message:NSLocalizedString("IrodoriL10n_Could_not_save_AI_character_selections", value: "Could not save AI character selections", comment: "Irodori and AI interface"),appendix:["error":AISafeError.code(error),"hasSavedReview":String(savedReview != nil),"pendingApply":String(savedReview?.result.peoplePlan != nil)],isForDebug:true)
        }
    }
    private func refreshReviewPeople()throws {
        guard var saved=savedReview else{throw AIAnalysisError.stale}
        let current=try load(saved.snapshot.chapter)
        let refreshed=try saved.snapshot.includingAddedPeople(from:current)
        if refreshed != saved.snapshot {
            saved.snapshot=refreshed;try reviews.save(saved);savedReview=saved
        }
        snapshot=refreshed
    }
    private func checkSavedReview() {
        do {savedReview=try reviews.load(novelID,initialChapter,mode:mode);resumeAvailable=savedReview != nil
            AppInformationLogger.AddLog(message:NSLocalizedString("IrodoriL10n_Confirm_resuming_AI_review", value: "Confirm resuming AI review", comment: "Irodori and AI interface"),appendix:["mode":mode.rawValue,"novelKey":String(AIAnalysisSnapshot.digest(novelID).prefix(12)),"entryPage":String(initialChapter),"savedPage":savedReview.map{String($0.snapshot.chapter)} ?? "none"],isForDebug:true)
        }
        catch {resumeAvailable=true;message=NSLocalizedString("IrodoriL10n_Could_not_load_the_saved_review_The_file_was_kept_Discard_it_or_chec", value: "Could not load the saved review. The file was kept. Discard it or check device storage.", comment: "Irodori and AI interface")}
    }
    private func resumeReview() {
        guard let saved=savedReview else{return}
        if integratedDialogue {
            do {
                let fresh=try load(saved.snapshot.chapter)
                guard fresh.novelID==saved.snapshot.novelID,fresh.hash==saved.snapshot.hash,fresh.quotes==saved.snapshot.quotes else{throw AIAnalysisError.stale}
                onFinished?()
            }catch{message=NSLocalizedString("AIAnalysis_SavedInputsChanged",value:"The saved draft is still on this device but its inputs changed. Discard it explicitly if you want to request a new analysis.",comment:"")}
            return
        }
        applyBlocked=false;snapshot=saved.snapshot;reviewDraft=saved.draft;merge=saved.mergeTargets ?? [:];selectedConnection=saved.connectionID
        let identity=store.records.first{$0.id.uuidString==saved.connectionID}?.analysisIdentity ?? ""
        session.restore(saved.result,identity:AIAnalysisSnapshot.digest(identity)==saved.identityHash ? identity : "")
        showFullReview=true
        do {
            let current=try load(saved.snapshot.chapter)
            if mode == .dialogue {try refreshReviewPeople()}
            else {guard current.hash==saved.snapshot.hash,current.quotes==saved.snapshot.quotes,(current.people==saved.snapshot.people || current.people==saved.result.peoplePlan?.expectedPeople) else{throw AIAnalysisError.stale}}
            message=NSLocalizedString("IrodoriL10n_Resumed_the_review_saved_on_this_device", value: "Resumed the review saved on this device.", comment: "Irodori and AI interface")
        } catch {applyBlocked=true;message=NSLocalizedString("IrodoriL10n_The_text_or_character_information_changed_so_applying_results_is_on", value: "The text or character information changed, so applying results is on hold. Results were not deleted.", comment: "Irodori and AI interface")}
    }
    private func discardReview() {
        do {try reviews.discard(novelID,savedReview?.snapshot.chapter ?? snapshot?.chapter ?? initialChapter,mode:mode);savedReview=nil;resumeAvailable=false;prepare(initialChapter);if discardAndExit || legacyReviewOnly{finishReview()}}
        catch {message=NSLocalizedString("IrodoriL10n_Could_not_discard_the_draft_Results_were_kept", value: "Could not discard the draft. Results were kept.", comment: "Irodori and AI interface")}
    }
    private func updateDraft(_ change:(inout AIDialogueReviewDraft)->Void) {
        do {try updateDraftThrowing(change)} catch {message=NSLocalizedString("IrodoriL10n_Could_not_save_the_draft_The_latest_change_was_not_applied", value: "Could not save the draft. The latest change was not applied.", comment: "Irodori and AI interface")}
    }
    private func updateDraftThrowing(_ change:(inout AIDialogueReviewDraft)throws->Void)throws {
        guard var saved=savedReview,saved.result.assignmentIDs.isEmpty else{throw AIAnalysisError.stale}
        var draft=reviewDraft;try change(&draft);saved.draft=draft
        try reviews.save(saved);savedReview=saved;reviewDraft=draft
    }
    private func prepare(_ chapter:Int) {
        applyBlocked=false;session.reset();reviewDraft = .init();correctingQuote=nil;merge=[:];applied=false;exitOnOK=false;message=nil;successNotice=nil
        do{snapshot=try load(chapter)}catch{snapshot=nil;message=AIChatGPTConnection.errorMessage(error)}
    }
    private func start() {
        guard let snapshot,let row,!resumeAvailable,!legacyReviewOnly else{return}
        do {
            if let previous=try reviews.load(novelID,snapshot.chapter,mode:mode) {
                savedReview=previous;resumeAvailable=true;return
            }
            let fresh=try load(snapshot.chapter)
            self.snapshot=fresh
            if mode == .dialogue,let unavailable=fresh.dialogueUnavailableMessage{message=unavailable;return}
            guard fresh.hash==snapshot.hash,fresh.people==snapshot.people,fresh.quotes==snapshot.quotes,(mode != .people || fresh.voiceCandidates==snapshot.voiceCandidates) else{throw AIAnalysisError.stale}
            UserDefaults.standard.set(selectedConnection,forKey:"AIAnalysis.lastConnection.v1")
            let client=try AIConfiguredAnalysisClient(store:store,id:row.id,chatGPT:chatGPT,compatible:compatible)
            reviewDraft = .init();correctingQuote=nil;merge=[:];applied=false;exitOnOK=false;message=nil;successNotice=nil
            session.start(snapshot:fresh,mode:mode,context:row.effectiveCapacity().context,client:client,identity:row.analysisIdentity,onlyUnassigned:integratedDialogue,beforePresent:{result in
                let initial=mode == .people ? Dictionary(uniqueKeysWithValues:result.people.filter{AIPersonMatching.exact($0.name,in:fresh.people).isEmpty}.map{($0.id,"new")}) : [:]
                let saved=AISavedDialogueReview(snapshot:fresh,mode:mode,mergeTargets:initial,result:result,draft:.init(),connectionID:row.id.uuidString,identityHash:AIAnalysisSnapshot.digest(row.analysisIdentity))
                guard try reviews.load(novelID,fresh.chapter,mode:mode)==nil else{throw AIAnalysisError.stale}
                try reviews.save(saved);savedReview=saved;merge=initial;resumeAvailable = true
                AppInformationLogger.AddLog(message:NSLocalizedString("IrodoriL10n_Saved_AI_review_on_this_device", value: "Saved AI review on this device", comment: "Irodori and AI interface"),appendix:["mode":mode.rawValue,"novelKey":String(AIAnalysisSnapshot.digest(snapshot.novelID).prefix(12)),"page":String(snapshot.chapter)],isForDebug:true)
            })
        } catch {session.reportFailure(error,mode:mode,connectionID:row.id.uuidString)}
    }
}

/// Keep the cancellation drain distinct from modal visibility. A provider can
/// take time to observe cancellation; do not begin another request meanwhile.
@MainActor final class AIBatchRunSession:ObservableObject {
    @Published private(set) var running=false
    @Published private(set) var busy=false
    @Published private(set) var progress=""
    private(set) var runID:UUID?
    private var task:Task<Void,Never>?
    private var owner:String?
    private var deferredRelease:(()->Void)?
    private let idleTimer:AppIdleTimerCoordinator
    init(idleTimer:AppIdleTimerCoordinator?=nil){self.idleTimer=idleTimer ?? .shared}
    private func releaseAwake(){if let owner{idleTimer.set(false,owner:owner);self.owner=nil}}
    func returned(){deferredRelease=nil}
    func leave(_ release:@escaping()->Void){stop();if busy{deferredRelease=release}else{release()}}
    func stop(){guard running else{return};running=false;task?.cancel();releaseAwake()}
    @discardableResult func start(_ initial:AIBatchDraft,load:@escaping(Int)throws->AIAnalysisSnapshot,rule:@escaping()throws->String,
                                   client:AITextCompleting,context:Int,failureLog:AIResponseLogStore?=nil,keepAwake:Bool=true,phaseAlreadySaved:@escaping(AIAnalysisSnapshot,AIAnalysisMode)throws->Bool={_,_ in false},checkpoint:@escaping(AIBatchDraft)throws->Void,
                                   complete:@escaping(AIBatchDraft)->Void,failed:@escaping(Error)->Void)->Bool {
        guard !busy,task==nil else{return false}
        runID=UUID();busy=true;running=true;progress=""
        if keepAwake {let owner="ai-batch-"+UUID().uuidString;self.owner=owner;idleTimer.set(true,owner:owner)}
        task=Task{@MainActor [self] in
            do {
                let value=try await AIBatchRunner.run(initial,load:load,rule:rule,client:client,context:context,failureLog:failureLog,phaseAlreadySaved:phaseAlreadySaved,checkpoint:{draft in
                    guard self.running,!Task.isCancelled else{throw CancellationError()};try checkpoint(draft)
                },progress:{page,mode in
                    guard self.running,!Task.isCancelled else{return}
                    let stage=mode == .people ? NSLocalizedString("AIBatch_People",value:"Character extraction",comment:"") : NSLocalizedString("AIBatch_Dialogue",value:"Speaker inference",comment:"")
                    self.progress=String(format:NSLocalizedString("AIBatch_Page",value:"Page %d",comment:""),page)+" — "+stage
                })
                if running,!Task.isCancelled{complete(value)}
            }catch{if running,!Task.isCancelled{failed(error)}}
            running=false;releaseAwake();task=nil;busy=false
            let release=deferredRelease;deferredRelease=nil;release?()
        }
        return true
    }
}

@MainActor enum AIBatchReviewAdoption {
    static func recover(_ draft:AIBatchDraft,store:AIBatchReviewStore,rule:()throws->String,load:(Int)throws->AIAnalysisSnapshot,committed:(AIBatchDraft)->Bool)throws->AIBatchDraft? {
        guard draft.reviewAdoptionID != nil,committed(draft) else{return draft}
        if draft.nextPage > draft.last {try store.discard(draft.novelID);return nil}
        let next=try draft.continuation(rule:rule(),load:load)
        if let next{try store.save(next)}
        return next
    }
    static func adopt(_ draft:AIBatchDraft,store:AIBatchReviewStore,rule:()throws->String,load:(Int)throws->AIAnalysisSnapshot,apply:(AIBatchDraft)throws->AIAnalysisApplySummary,committed:(AIBatchDraft)->Bool)throws->(AIAnalysisApplySummary,AIBatchDraft?) {
        var intent=draft
        if intent.reviewAdoptionID==nil {
            _ = try intent.completedPrefix()
            intent.reviewAdoptionID=UUID().uuidString
            try store.save(intent)
        }
        let summary:AIAnalysisApplySummary
        do{summary=try apply(intent)}catch{
            if !committed(intent) {intent.reviewAdoptionID=nil;try? store.save(intent)}
            throw error
        }
        guard committed(intent) else{throw AIAnalysisError.stale}
        return (summary,try recover(intent,store:store,rule:rule,load:load,committed:committed))
    }
}

@MainActor final class AIBatchPageReviewContext:Identifiable {
    let id=UUID(),novelID:String,firstPage:Int,lastChapter:Int
    private let store:AIBatchReviewStore,owner:UUID,load:(Int)throws->AIAnalysisSnapshot,rule:()throws->String
    init(novelID:String,chapter:Int,lastChapter:Int,store:AIBatchReviewStore,owner:UUID,load:@escaping(Int)throws->AIAnalysisSnapshot,rule:@escaping()throws->String){self.novelID=novelID;firstPage=chapter;self.lastChapter=lastChapter;self.store=store;self.owner=owner;self.load=load;self.rule=rule}
    func current()throws->AIBatchDraft {
        guard store.owns(novelID,owner:owner),let value=try store.load(novelID),value.autoRunID==nil else{throw AIAnalysisError.stale}
        let activeRule=try rule()
        if let rebased=try value.rebasedReview(rule:activeRule,load:load){try store.save(rebased);return rebased}
        try value.validateCurrent(rule:activeRule,load:load);return value
    }
    private func editable()throws->AIBatchDraft {
        let value=try current();guard value.reviewAdoptionID==nil else{throw AIAnalysisError.stale};return value
    }
    func revise(chapter:Int,quotes:Set<String>,personID:String?)throws {var value=try editable();try value.revise(chapter:chapter,quotes:quotes,personID:personID);try store.save(value)}
    func setAccepted(personID:String,accepted:Bool)throws {
        var value=try editable()
        guard let person=value.newPeople.first(where:{$0.id==personID}),value.mergedPeople?[personID]==nil else{throw AIAnalysisError.stale}
        if accepted{
            let others=value.inferenceDictionary.filter{$0.id != personID}
            for spelling in [value.provisionalName(person)]+value.provisionalAliases(person) where !AIPersonMatching.exact(spelling,in:others).isEmpty {throw CharacterAliasError.ambiguous(spelling)}
            value.rejectedPeople.remove(personID)
        }else{value.rejectedPeople.insert(personID)}
        try store.save(value)
    }
    func merge(_ source:String,into target:String)throws {var value=try editable();try value.mergePerson(source,into:target);try store.save(value)}
    func setExistingVoiceChoice(_ id:String,accepted:Bool)throws {
        var value=try editable()
        guard value.existingDetections.contains(where:{$0.personID==id && $0.recommendation != nil}) else{throw AIAnalysisError.stale}
        var choices=value.acceptedExistingVoices ?? []
        if accepted{choices.insert(id)}else{choices.remove(id)}
        value.acceptedExistingVoices=choices;try store.save(value)
    }
    func editPerson(_ person:String,name:String,aliases:[String])throws {var value=try editable();try value.editDraftPerson(person,name:name,aliases:aliases);try store.save(value)}
    func rejectPerson(_ id:String,expectedCount:Int)throws {
        var value=try editable()
        guard value.isAccepted(id),value.newPeople.contains(where:{$0.id==id}),value.draftReferenceCount(id)==expectedCount else{throw AIAnalysisError.stale}
        value.rejectedPeople.insert(id);try store.save(value)
    }
    func rename(_ person:String,name:String)throws {var value=try editable();try value.renameDraftPerson(person,name:name);try store.save(value)}
    func setVoice(_ person:String,voice:String)throws {var value=try editable();guard value.newPeople.contains(where:{$0.id==person}),value.mergedPeople?[person]==nil else{throw AIAnalysisError.stale};var voices=value.personVoices ?? [:];voices[person]=voice;value.personVoices=voices;try store.save(value)}
    func setAvatar(_ person:String,style:String)throws {var value=try editable();guard value.newPeople.contains(where:{$0.id==person}),value.mergedPeople?[person]==nil else{throw AIAnalysisError.stale};var avatars=value.personAvatars ?? [:];avatars[person]=style;value.personAvatars=avatars;try store.save(value)}
}

@available(iOS 16, *)
private struct AIBatchPageReviewHost:UIViewControllerRepresentable {
    let context:AIBatchPageReviewContext
    let close:()->Void
    func makeUIViewController(context _:Context)->UINavigationController {
        let screen=ManualDialogueViewController(style:.insetGrouped);screen.novelID=context.novelID;screen.chapterNumber=context.firstPage;screen.batchReviewContext=context;screen.onCloseBatchReview=close
        return UINavigationController(rootViewController:screen)
    }
    func updateUIViewController(_ controller:UINavigationController,context:Context){}
}

@available(iOS 16, *)
@MainActor struct AIBatchAnalysisView:View {
    let novelID:String,initialChapter:Int,lastChapter:Int
    @ObservedObject var store:AIConnectionStore
    let chatGPT:AIChatGPTConnection,compatible:AICompatibleConnection
    let load:(Int)throws->AIAnalysisSnapshot,rule:()throws->String,apply:(AIBatchDraft)throws->AIAnalysisApplySummary
    var reviewCommitted:((AIBatchDraft)->Bool)?=nil
    var onReviewAvailable:((Int,String)->Void)?=nil
    var localLoad:((Int,String?)throws->AIAnalysisSnapshot)?=nil
    var localReceipt:((AIAnalysisSnapshot,AIAnalysisMode)throws->Bool)?=nil
    var publishLocal:((AIBatchDraft)throws->Void)?=nil
    var localReviewChapters:(()->[Int])?=nil
    var settleLocal:((Int,Bool)throws->Void)?=nil
    var loadLocalEvidence:(()->[AIAnalysisRealmStore.LocalEvidence])?=nil
    var adoptLocalVoice:((String,String)throws->Bool)?=nil
    @State private var localEvidence:[AIAnalysisRealmStore.LocalEvidence]=[]
    @State private var pendingLocalChapters:[Int]=[]
    @State private var localScope=0
    @State private var confirmLocalReview=false
    private var usesNewLocalWorkflow:Bool {localLoad != nil && draft?.autoRunID==nil && (draft==nil || draft?.localPendingRunID != nil)}
    private func inputLoad(_ chapter:Int)throws->AIAnalysisSnapshot{
        if let run=draft?.localPendingRunID ?? reviewedBatch?.localPendingRunID,let localLoad{return try localLoad(chapter,run)}
        return try load(chapter)
    }
    private func phaseSaved(_ source:AIAnalysisSnapshot,_ mode:AIAnalysisMode)throws->Bool {
        usesNewLocalWorkflow ? (try localReceipt?(source,mode) ?? false):false
    }
    private func planFor(_ value:AIBatchDraft,rule:String)throws->AIBatchDraft.PhasePlan {
        try value.phasePlan(rule:rule,load:inputLoad,phaseAlreadySaved:value.localPendingRunID == nil ? {_,_ in false}:phaseSaved)
    }
    private func refreshLocalList(){pendingLocalChapters=localReviewChapters?() ?? [];localEvidence=loadLocalEvidence?() ?? []}
    private func settleLocalPage(accept:Bool){
        do{try settleLocal?(localScope,accept);refreshLocalList()}catch{message=error.localizedDescription}
    }
    private var discardTitle:String {
        if draft?.localPendingRunID != nil {return l("DiscardLocalWork","Discard unfinished work (keep pending results)")}
        return draft?.autoRunID != nil ? l("CloseAuto","Close automatic run (keep assignments)"):l("Discard","Discard saved draft")
    }
    var hasConfiguredRule=true
    var onConfigureRule:(()->Void)?=nil
    var onLegacyReview:((Int,AIAnalysisMode)->Void)?=nil
    var initialStatus=""
    var directlyResume=false
    var sharedOwner:UUID?=nil
    var entryMode:AIAnalysisMode?=nil
    var additionalMode:AIAnalysisMode?=nil
    @State private var requestedAdditional:AIAnalysisMode?
    @State private var castAvailable:Bool?
    @State private var legacyWorks:[AIBatchDraft.PhaseWork]=[]
    private var furtherMode:AIAnalysisMode? {requestedAdditional ?? additionalMode}
    private var requestingAdditional:Bool {
        guard let draft,let furtherMode,draft.complete,draft.onePageEntry==true else{return false}
        return furtherMode == .people ? !draft.phases.extractsPeople:!draft.phases.infersSpeakers
    }
    private var readyForChosenMode:Bool {
        hasConfiguredRule || ((draft?.phases ?? phases) == .peopleOnly && !requestingAdditional)
    }
    private var speakerOnlyBlocked:Bool {
        (draft?.phases ?? phases) == .dialogueOnly && draft?.complete != true && castAvailable == false
    }
    var autoBegin:((AIBatchDraft)throws->Void)?=nil
    var autoApply:((AIBatchDraft)throws->Int)?=nil
    var autoStatus:((AIBatchDraft)throws->(Int,Bool))?=nil
    var autoUndo:((String)throws->Int)?=nil
    var autoHistory:(()throws->[AIAnalysisRealmStore.AutoRunSummary])?=nil
    var windowScene:UIWindowScene?=nil
    struct OfflineScope {
        fileprivate let client:AITextCompleting
        fileprivate let connection:UUID
        fileprivate let diagnostics:AIResponseLogStore
    }
    var reviews=AIBatchReviewStore()
    var offlineScope:OfflineScope?=nil
    private var ordinaryCloud:Bool {offlineScope == nil && RealmUtil.IsUseCloudRealm()}
    @State private var first=1
    @State private var last=1
    @State private var connection=""
    @State private var message=""
    @State private var draft:AIBatchDraft?
    @State private var pageReview:AIBatchPageReviewContext?
    @State private var autoReviewPending=false
    @StateObject private var session=AIBatchRunSession()
    @State private var foreground=true
    @State private var presentedRun:UUID?
    @State private var owner=UUID()
    private var leaseOwner:UUID {sharedOwner ?? owner}
    @State private var locked=false
    @State private var loadFailed=false
    @State private var confirmSend=false
    @State private var extensionLast:Int?=nil
    @State private var previewPlan:AIBatchDraft.PhasePlan?=nil
    @State private var reviewedBatch:AIBatchDraft?=nil
    @State private var confirmApply=false
    @State private var confirmDropSinglePhase=false
    @State private var confirmDiscard=false
    @State private var automatic=false
    @State private var phases:AIBatchPhases = .both
    @State private var autoApplied=0
    @State private var autoCancelled=false
    @State private var confirmUndo=false
    @State private var history:[AIAnalysisRealmStore.AutoRunSummary]=[]
    @State private var undoID:String?
    @State private var consentIdentity=""
    private var row:AIConnectionRecord?{store.records.first{$0.id.uuidString==connection}}
    private func l(_ key:String,_ english:String)->String{NSLocalizedString("AIBatch_"+key,value:english,comment:"Consecutive page AI analysis")}
    private var running:Bool{session.running}
    private var busy:Bool{session.busy || presentedRun != nil}
    // The app is UIKit-hosted; SwiftUI's scenePhase can remain inactive in
    // this hosting controller. Observe its actual window scene instead.
    private var actuallyForeground:Bool {UIApplication.shared.applicationState == .active && (windowScene.map{$0.activationState == .foregroundActive} ?? true)}
    var body:some View {
        List {
            if !pendingLocalChapters.isEmpty {
                Section(l("LocalPendingTitle","Pending AI results on this device")){
                    ForEach(pendingLocalChapters,id:\.self){chapter in
                        Button(String(format:l("ReviewLocalPage","Review pending results on page %d…"),chapter)){
                            localScope=chapter;confirmLocalReview=true
                        }.disabled(busy || draft?.localPendingRunID != nil).accessibilityIdentifier("AIBatchLocalReview-\(chapter)")
                        ForEach(localEvidence.filter{$0.chapter==chapter}){entry in
                            VStack(alignment:.leading,spacing:6){
                                Text(entry.detection.name).font(.headline)
                                Text(entry.detection.evidence).font(.footnote)
                                if let reason=entry.detection.reason,!reason.isEmpty{Text(reason).font(.footnote)}
                                if entry.canAdoptVoice,let voice=entry.voiceLabel,let adoptLocalVoice {
                                    Text(String(format:l("LocalSuggestedVoice","Suggested voice: %@"),voice)).font(.footnote)
                                    Button(l("AdoptLocalVoice","Adopt only this voice")){
                                        do{_ = try adoptLocalVoice(entry.receiptID,entry.detection.personID);refreshLocalList()}catch{message=error.localizedDescription}
                                    }.buttonStyle(.borderless).disabled(busy || draft?.localPendingRunID != nil)
                                    .accessibilityIdentifier("AIBatchLocalVoice-\(entry.detection.personID)")
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Text(l("Explanation","Analyze one page at a time: discover characters, recommend eligible voices, update a temporary dictionary, then infer speakers. Merge characters or change voices and icons during draft review. Nothing is registered or applied until you confirm.")).font(.footnote)
                if let draft {Text("\(draft.first)–\(draft.last)");Text(String(format:l("Progress","Completed pages: %d / %d"),draft.completedPages,draft.last-draft.first+1)).accessibilityIdentifier("AIBatchProgress")
                    Text(draft.phases.title)
                    if !draft.complete,!autoCancelled {let page=draft.pages.first(where:{!draft.isComplete($0)});let stage=draft.nextStage == .people ? l("People","Character extraction"):l("Dialogue","Speaker inference");Text(String(format:l("NextStage","Next: page %d — %@"),draft.nextPage,stage));if let state=page?.stage{Text(String(format:l("SavedChunks","Saved request results: %d"),state.completed));if state.responseUnknown{Text(l("ResponseUnknown","The previous request may have been submitted, but its response was not saved. Explicit resume may send that request again.")).font(.footnote)}}}
                }
                if let draft,draft.onePageEntry != true,draft.autoRunID==nil,draft.reviewAdoptionID==nil,!busy,draft.last<min(lastChapter,draft.first+AIBatchDraft.maximumPages-1) {
                    Stepper(String(format:l("Last","Last page: %d"),extensionLast ?? draft.last),value:Binding(get:{extensionLast ?? draft.last},set:{extensionLast=$0}),in:draft.last...min(lastChapter,draft.first+AIBatchDraft.maximumPages-1))
                        .accessibilityIdentifier("AIBatchExtendLast")
                }
                if let draft,draft.localPendingRunID==nil,draft.onePageEntry==true,draft.complete,draft.phases != .both,draft.reviewAdoptionID==nil,!busy {
                    let missing:AIAnalysisMode = draft.phases.extractsPeople ? .dialogue:.people
                    Button(l("AnalyzeMissingPhase","Analyze the remaining phase on this page")){
                        requestedAdditional=missing;prepareConsent()
                    }.disabled(!hasConfiguredRule || (missing == .dialogue && draft.inferenceDictionary.isEmpty)).accessibilityIdentifier("AIBatchMissingPhase")
                    if missing == .dialogue,draft.inferenceDictionary.isEmpty {Text(AIAnalysisError.dialogueOnlyNoCharacters.localizedDescription).font(.footnote).accessibilityIdentifier("AIBatchNoCast")}
                }
                if !hasConfiguredRule {
                    Text(l("RuleRequired","Set up dialogue detection before assigning speakers. You can still extract characters. Saved reviews are kept.")).font(.footnote)
                    if let onConfigureRule {Button(l("ConfigureRule","Configure dialogue detection…"),action:onConfigureRule)}
                }
                if let onLegacyReview {
                    ForEach(legacyWorks.indices,id:\.self){index in
                        let work=legacyWorks[index]
                        let phase=work.mode == .people ? l("People","Character extraction"):l("Dialogue","Speaker inference")
                        Button(String(format:l("OpenLegacy","Open saved single-page review (page %d: %@)…"),work.chapter,phase)){
                            onLegacyReview(work.chapter,work.mode)
                        }.disabled(busy).accessibilityIdentifier("AIBatchLegacyReview-\(work.chapter)-\(work.mode.rawValue)")
                    }
                }
                if speakerOnlyBlocked {Text(AIAnalysisError.dialogueOnlyNoCharacters.localizedDescription).font(.footnote).accessibilityIdentifier("AIBatchNoCast")}
                if draft==nil {
                    if usesNewLocalWorkflow && !automatic {Text(l("LocalPendingNotice","Results are used for playback as pending on this device. Confirm or reject them by page. Pending results do not sync or go into backups.")).font(.footnote)}
                    Picker(l("Phases","Analyze"),selection:$phases){ForEach(AIBatchPhases.allCases.filter{$0 != .dialogueOnly || castAvailable != false},id:\.self){Text($0.title).tag($0)}}.accessibilityIdentifier("AIBatchPhases").onChange(of:phases){value in
                        if value != .both{automatic=false;last=min(last,first+AIBatchDraft.maximumPages-1)}
                    }
                    if castAvailable == false,phases != .dialogueOnly {Text(AIAnalysisError.dialogueOnlyNoCharacters.localizedDescription).font(.footnote).accessibilityIdentifier("AIBatchNoCast")}
                    Picker(l("Mode","Apply mode"),selection:$automatic){Text(l("ReviewMode","Review before applying")).tag(false);if offlineScope==nil {Text(l("AutoMode","Apply automatically")).tag(true)}}.disabled(offlineScope != nil || phases != .both || ordinaryCloud || autoApply==nil).accessibilityIdentifier("AIBatchMode").onChange(of:automatic){value in last=min(last,min(lastChapter,first+AIBatchDraft.pageLimit(automatic:value)-1))}
                    if automatic{Text(l("AutoNotice","New characters and unassigned dialogue are saved as each page finishes. Existing assignments are kept.")).font(.footnote)}
                    if ordinaryCloud{Text(l("AutoLocalOnly","Automatic application is available only while in local mode.")).font(.footnote)}
                    Stepper(String(format:l("First","First page: %d"),first),value:$first,in:1...max(1,lastChapter)).accessibilityIdentifier("AIBatchFirstPage").onChange(of:first){v in last=min(max(v,last),min(lastChapter,v+AIBatchDraft.pageLimit(automatic:automatic)-1));refreshAvailability()}
                    Stepper(String(format:l("Last","Last page: %d"),last),value:$last,in:first...max(first,min(lastChapter,first+AIBatchDraft.pageLimit(automatic:automatic)-1))).accessibilityIdentifier("AIBatchLastPage").onChange(of:last){_ in refreshAvailability()}
                    Button(String(format:l("MaximumRange","Use maximum range (%d pages)"),AIBatchDraft.pageLimit(automatic:automatic))){last=min(lastChapter,first+AIBatchDraft.pageLimit(automatic:automatic)-1)}.accessibilityIdentifier("AIBatchMaximumRange")
                }
                Picker(l("Connection","Connection"),selection:$connection){Text(l("None","Not selected")).tag("");ForEach(store.records){Text($0.name).tag($0.id.uuidString)}}.disabled(draft != nil || busy || offlineScope != nil)
                if offlineScope==nil {TabSafeNavigationLink(l("Settings","AI connection settings")){AIConnectionSettingsView(store:store,connection:chatGPT,compatible:compatible)}.disabled(busy)}
                if session.busy && !running {Text(l("Stopping","Waiting for the current request to stop…")).font(.footnote)}
                if !running && !loadFailed && !autoCancelled && (((draft?.complete != true || requestingAdditional || (extensionLast ?? 0) > (draft?.last ?? Int.max)) && draft?.reviewAdoptionID == nil) || (draft?.autoRunID != nil && autoApplied < (draft?.completedPages ?? 0))) {
                    Button(draft == nil ? l("Start","Start analysis…") : l("Resume","Resume analysis…")){prepareConsent()}.disabled(!locked || busy || !foreground || row?.modelID.isEmpty != false || !readyForChosenMode || speakerOnlyBlocked).accessibilityIdentifier("AIBatchStart")
                }
                if !message.isEmpty{Text(message).font(.footnote)}
            }
            if let draft,!running {
                if let run=draft.autoRunID {
                    Text(l("AutoMode","Apply automatically"));Text(String(format:l("AutoProgress","Applied pages: %d / %d"),autoApplied,draft.last-draft.first+1)).accessibilityIdentifier("AIBatchAutoApplied")
                    Text(l("RunID","Run ID")+": "+run).font(.caption)
                    if autoCancelled {Text(l("AutoUndone","This run was undone and cannot be resumed."))}
                    else {Button(l("UndoAuto","Undo this automatic run…"),role:.destructive){undoID=run;confirmUndo=true}.disabled(busy || ordinaryCloud).accessibilityIdentifier("AIBatchUndoAuto")}
                } else if draft.localPendingRunID==nil {
                ForEach(draft.pages,id:\.chapter){page in
                    Section(String(format:l("Page","Page %d"),page.chapter)) {
                        ForEach(page.newPeople ?? []){person in
                            if let target=draft.mergedPeople?[person.id] {VStack(alignment:.leading){Text(person.name+" → "+(draft.dictionary.first{$0.id==target}?.name ?? ""));Text(person.evidence).font(.caption)}}
                            else {Toggle(isOn:Binding(get:{draft.isAccepted(person.id)},set:{selected in edit{if selected{$0.rejectedPeople.remove(person.id)}else{$0.rejectedPeople.insert(person.id)}}})) {VStack(alignment:.leading){Text(person.name);Text(person.evidence).font(.caption)}}}
                        }
                        if draft.isComplete(page) {Button(l("ReviewPage","Review dialogue in text…")){openPageReview(page.chapter)}.accessibilityIdentifier("AIBatchReviewPage-\(page.chapter)")}
                    }.disabled(busy)
                }
                if draft.completedPages>0 {Button(draft.complete ? l("Apply","Confirm selected characters and assignments…"):l("ApplyCompleted","Adopt completed pages…")){confirmApply=true}.disabled(!locked || busy).accessibilityIdentifier("AIBatchApply")}
                }
            }
            if !running,!history.isEmpty {
                Section(l("AutoHistory","Past automatic runs")){ForEach(history.filter{$0.id != draft?.autoRunID}){run in
                    VStack(alignment:.leading){Text("\(run.first)–\(run.last) · \(run.applied)");Text(run.id).font(.caption);if !run.cancelled{Button(l("UndoAuto","Undo this automatic run…"),role:.destructive){undoID=run.id;confirmUndo=true}.disabled(busy || ordinaryCloud)}}
                }}
            }
            if let draft,draft.localPendingRunID==nil,draft.onePageEntry==true,draft.phases == .both,!draft.complete,draft.pages.contains(where:{draft.isReviewable($0)}),!running {
                Button(l("DropUnfinishedSinglePhase","Keep only the finished phase…")){confirmDropSinglePhase=true}.disabled(!locked || busy).accessibilityIdentifier("AIBatchDropOnePagePending")
            }
            if (draft != nil || loadFailed) && !running {Button(discardTitle,role:.destructive){confirmDiscard=true}.disabled(!locked || busy || (!loadFailed && draft?.autoRunID != nil && !autoCancelled && (draft?.complete != true || autoApplied < (draft?.completedPages ?? 0))))}
        }.navigationTitle(l("Title","Analyze consecutive pages…"))
            .onAppear{foreground=actuallyForeground;session.returned();open();refreshAvailability();refreshLocalList()}.onDisappear{stop();presentedRun=nil;if locked,pageReview==nil,sharedOwner==nil{let store=reviews,id=novelID,lease=leaseOwner;session.leave{store.release(id,owner:lease)};locked=false}}
            .onChange(of:busy){_ in showPendingReview()}
            .onChange(of:foreground){_ in showPendingReview()}
            .fullScreenCover(item:$pageReview,onDismiss:{do{draft=try reviews.load(novelID)}catch{message=error.localizedDescription}}){context in AIBatchPageReviewHost(context:context,close:{pageReview=nil})}
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)){_ in foreground=false;stop()}
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)){_ in foreground=actuallyForeground}
            .onReceive(NotificationCenter.default.publisher(for:UIScene.willDeactivateNotification)){note in if let windowScene,(note.object as? UIScene) === windowScene{foreground=false;stop()}}
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didActivateNotification)){note in if let windowScene,(note.object as? UIScene) === windowScene{foreground=actuallyForeground}}
            .sheet(isPresented:Binding(get:{running},set:{if !$0,let shown=presentedRun,shown==session.runID{stop()}}),onDismiss:{let shown=presentedRun;presentedRun=nil;if let shown,shown==session.runID,running{stop()};showPendingReview()}){
                AIAnalysisProgressModal(progress:session.progress,notice:l("KeepOpen","Keep this screen open. Going to the background interrupts analysis. Completed results are saved and you can resume from where you stopped."),cancelLabel:l("Stop","Stop"),cancel:{stop()})
                    .onAppear{presentedRun=session.runID}
            }
            .alert(offlineScope == nil ? l("Send","Send this information to AI?") : l("OfflineConsent","Analyze locally?"),isPresented:$confirmSend){Button(l("Cancel","Cancel"),role:.cancel){};Button(offlineScope == nil ? l("SendAction","Send and analyze") : l("OfflineStart","Analyze locally")){start()}} message:{if offlineScope != nil {Text(l("OfflineNotice","This preview uses synthetic responses on this device. Nothing is sent.")+planDetails)} else {Text((reviewedBatch?.phases ?? draft?.phases ?? phases).title+"\n"+(automatic ? l("AutoMode","Apply automatically")+"\n"+l("AutoNotice","New characters and unassigned dialogue are saved as each page finishes. Existing assignments are kept.")+"\n\n":l("ReviewMode","Review before applying")+"\n\n")+String(format:l("Disclosure","Destination: %@ / %@ / %@. The text, dialogue ranges and character dictionary of pages %d–%d will be sent one page at a time, including temporary characters from earlier pages. Character extraction also sends the four attributes and opaque IDs of approved voice candidates. Requests may use your allowance or incur charges. Auto-lock is disabled during analysis, but closing or backgrounding the app interrupts it. Drafts are stored only on this device and can be resumed."),row?.baseURL ?? row?.provider.rawValue ?? "",row?.name ?? "",row?.modelID ?? "",draft?.first ?? first,(extensionLast ?? draft?.last ?? last))+planDetails)}}
            .alert(l("Apply","Confirm selected characters and assignments…"),isPresented:$confirmApply){Button(l("Cancel","Cancel"),role:.cancel){};Button(l("Confirm","Confirm")){finish()}} message:{Text(l("ApplyNotice","Only selected new characters and compatible dialogue candidates will be saved. Existing assignments will not be overwritten."))}
            .alert(l("DropUnfinishedSinglePhase","Keep only the finished phase…"),isPresented:$confirmDropSinglePhase){
                Button(l("Cancel","Cancel"),role:.cancel){}
                Button(l("Confirm","Confirm")){do{guard let latest=try reviews.load(novelID),locked,!busy else{throw AIAnalysisError.stale};let kept=try latest.droppingUnfinishedOnePagePhase();try reviews.save(kept);draft=kept}catch{message=error.localizedDescription}}
            } message:{Text(l("DropUnfinishedSinglePhaseNotice","Only the unfinished phase is discarded. Completed results and their edits are kept."))}
            .alert(l("UndoAuto","Undo this automatic run…"),isPresented:$confirmUndo){Button(l("Cancel","Cancel"),role:.cancel){};Button(l("UndoAutoConfirm","Undo automatic assignments"),role:.destructive){undoRun()}} message:{Text(l("UndoNotice","Only untouched assignments from this run are removed. Characters and later manual choices are kept. The run cannot be resumed."))}
            .alert(discardTitle,isPresented:$confirmDiscard){Button(l("Cancel","Cancel"),role:.cancel){};Button(l("Confirm","Confirm"),role:.destructive){do{try reviews.discard(novelID);draft=nil;loadFailed=false;message="";automatic=false;autoCancelled=false;autoApplied=0;history=try autoHistory?() ?? [];refreshLocalList()}catch{message=error.localizedDescription}}}
            .confirmationDialog(String(format:l("Page","Page %d"),localScope),isPresented:$confirmLocalReview,titleVisibility:.visible){
                Button(l("AcceptLocalPage","Confirm this page")){settleLocalPage(accept:true)}
                Button(l("RejectLocalPage","Reject this page"),role:.destructive){settleLocalPage(accept:false)}
                Button(l("Cancel","Cancel"),role:.cancel){}
            } message:{Text(l("RejectLocalNotice","Only pending AI results for this page are affected. Rejected phases can be analyzed again."))}

    }
    private func open(){
        guard !locked else{return};locked=reviews.acquire(novelID,owner:leaseOwner)
        if message.isEmpty{message=initialStatus}
        guard locked else{message=l("Busy","This novel is already open in another batch analysis screen.");return}
        history=offlineScope == nil ? (try? autoHistory?()) ?? [] : []
        first=min(max(1,initialChapter),max(1,lastChapter));last=first
        do{draft=try reviews.load(novelID);loadFailed=false;if offlineScope != nil,let draft,draft.localPendingRunID==nil {throw AIAnalysisError.stale};if let local=draft,local.localPendingRunID != nil {
            guard let publishLocal else{throw AIAnalysisError.stale}
            if local.completedPages>0 {try publishLocal(local)}
            if local.complete {try reviews.discard(novelID);draft=nil}
        };if let saved=draft,let reviewCommitted{draft=try AIBatchReviewAdoption.recover(saved,store:reviews,rule:rule,load:load,committed:reviewCommitted)};if let draft{connection=draft.connectionID;phases=draft.phases;automatic=draft.autoRunID != nil;if automatic{let status=try autoStatus?(draft) ?? (0,false);autoApplied=status.0;autoCancelled=status.1 || draft.autoCancelled==true}else if directlyResume,draft.reviewAdoptionID==nil,!draft.complete{prepareConsent()}}else if connection.isEmpty{let previous=offlineScope?.connection.uuidString ?? (UserDefaults.standard.string(forKey:"AIAnalysis.lastConnection.v1") ?? "");connection=store.records.contains{$0.id.uuidString==previous} ? previous : store.records.first?.id.uuidString ?? ""}}catch{loadFailed=true;message=error.localizedDescription}
    }
    private func refreshAvailability() {
        let saved=try? reviews.load(novelID)
        if let saved {
            castAvailable=(try? (saved.rebasedReview(rule:rule(),load:load) ?? saved).inferenceDictionary.isEmpty).map{ !$0 }
        }else{
            castAvailable=(try? load(first).people.isEmpty).map{ !$0 }
        }
        if saved==nil,castAvailable==false,phases == .dialogueOnly {phases = .both}
        legacyWorks=[]
        guard offlineScope==nil,onLegacyReview != nil else{return}
        let single=AIDialogueReviewStore()
        let bounds=saved.map{$0.first...$0.last} ?? (min(first,last)...max(first,last))
        // Legacy extraction is one file per novel; dialogue is one per page.
        if single.exists(novelID,first,mode:.people) {
            let chapter=(try? single.load(novelID,first,mode:.people)?.snapshot.chapter) ?? first
            legacyWorks.append(.init(chapter:chapter,mode:.people))
        }
        for chapter in bounds where single.exists(novelID,chapter,mode:.dialogue) {
            legacyWorks.append(.init(chapter:chapter,mode:.dialogue))
        }
    }
    private func edit(_ change:(inout AIBatchDraft)->Void){guard locked,!busy,pageReview==nil else{return};do{guard var value=try reviews.load(novelID) else{throw AIAnalysisError.stale};change(&value);try reviews.save(value);draft=value}catch{message=error.localizedDescription}}
    private func openPageReview(_ chapter:Int){guard offlineScope==nil,locked,!busy,pageReview==nil else{return};do{let context=AIBatchPageReviewContext(novelID:novelID,chapter:chapter,lastChapter:lastChapter,store:reviews,owner:leaseOwner,load:load,rule:rule);let current=try context.current();guard current.pages.contains(where:{$0.chapter==chapter && current.isComplete($0)}) else{throw AIAnalysisError.stale};if let onReviewAvailable{if sharedOwner==nil{reviews.release(novelID,owner:leaseOwner);locked=false};onReviewAvailable(chapter,message)}else{pageReview=context}}catch{message=error.localizedDescription}}
    private func showPendingReview(){guard offlineScope==nil,autoReviewPending,!busy,foreground,actuallyForeground,locked,pageReview==nil else{return};autoReviewPending=false;guard let draft else{return};let completed=draft.pages.filter{draft.isReviewable($0)};if let page=completed.first(where:{$0.chapter==initialChapter}) ?? completed.first{if let onReviewAvailable{if sharedOwner==nil{reviews.release(novelID,owner:leaseOwner);locked=false};onReviewAvailable(page.chapter,message)}else if page.dialogue != nil{openPageReview(page.chapter)}}}
    private func stop(){guard running else{return};session.stop();message=l("Stopped","Stopped. Saved results are kept; resume explicitly to continue.")}
    private func undoRun(){guard locked,!busy,let id=undoID,let autoUndo else{return};do{let count=try autoUndo(id);if var value=draft,value.autoRunID==id{autoCancelled=true;value.autoCancelled=true;try reviews.save(value);draft=value};history=try autoHistory?() ?? [];message=String(format:l("UndoneCount","Removed %d automatic assignments."),count)}catch{message=error.localizedDescription}}
    private var planDetails:String {
        guard let plan=previewPlan else{return ""}
        func list(_ work:[AIBatchDraft.PhaseWork])->String {
            work.prefix(12).map{String($0.chapter)+" · "+($0.mode == .people ? l("People","Character extraction"):l("Dialogue","Speaker inference"))}.joined(separator:", ")+(work.count>12 ? " …":"")
        }
        let action=offlineScope == nil ? l("PlanSend","Phases to send (%d): %@") : l("OfflinePlan","Local phases to run (%d): %@")
        return "\n\n"+String(format:action,plan.remaining.count,list(plan.remaining))+"\n"+String(format:l("PlanSkip","Already saved or not needed (%d): %@"),plan.saved.count+plan.notNeeded.count,list(plan.saved+plan.notNeeded))
    }
    private func rejectOverlappingSingleDrafts(_ plan:AIBatchDraft.PhasePlan)throws {
        try rejectOverlappingSingleDrafts(plan.remaining)
    }
    private func rejectOverlappingSingleDrafts(_ work:[AIBatchDraft.PhaseWork])throws {
        guard offlineScope==nil else{return}
        let single=AIDialogueReviewStore()
        for item in work where single.exists(novelID,item.chapter,mode:item.mode) {
            if !legacyWorks.contains(where:{$0.mode == item.mode && ($0.chapter == item.chapter || item.mode == .people)}) {
                legacyWorks.append(item)
            }
            throw AIAnalysisError.overlappingSingleDraft
        }
    }
    private func verifyAutomaticLegacyOverlap(_ current:AIBatchDraft?)throws {
        let lower=current?.nextPage ?? first,upper=current?.last ?? last
        guard current?.complete != true,lower<=upper else{return}
        let work=(lower...upper).flatMap{chapter in [AIAnalysisMode.people,.dialogue].map{AIBatchDraft.PhaseWork(chapter:chapter,mode:$0)}}
        try rejectOverlappingSingleDrafts(work)
    }
    private func prepareConsent() {
        guard readyForChosenMode else{return}
        consentIdentity=row?.analysisIdentity ?? "";reviewedBatch=nil;previewPlan=nil
        if automatic || draft?.autoRunID != nil {
            do{try verifyAutomaticLegacyOverlap(draft);confirmSend=true}catch{message=error.localizedDescription};return
        }
        do{
            guard let row else{throw AIAnalysisError.noConnection}
            let activeRule=try rule();var value:AIBatchDraft
            if let draft {
                guard draft.identityHash==AIAnalysisSnapshot.digest(row.analysisIdentity),draft.connectionID==row.id.uuidString else{throw AIAnalysisError.stale}
                value=try (draft.rebasedReview(rule:activeRule,load:inputLoad) ?? draft).extending(to:extensionLast ?? draft.last)
            }else{
                value=try AIBatchDraft.begin(first:first,last:last,source:inputLoad(first),rule:activeRule,connectionID:row.id.uuidString,identity:row.analysisIdentity,phases:phases,onePageEntry:first==last && !automatic)
                if usesNewLocalWorkflow && !automatic {value.localPendingRunID=UUID().uuidString}
            }
            if requestingAdditional,let furtherMode {
                if furtherMode == .dialogue,value.inferenceDictionary.isEmpty{throw AIAnalysisError.dialogueOnlyNoCharacters}
                value=try value.addingOnePagePhase(furtherMode)
            }
            try value.validateSpeakerOnlyCast()
            let plan=try planFor(value,rule:activeRule)
            try rejectOverlappingSingleDrafts(plan)
            previewPlan=plan;reviewedBatch=value
            if plan.remaining.isEmpty {
                if !value.complete,value.localPendingRunID==nil {let finished=try value.completingLocalPhases(rule:activeRule,load:inputLoad);try reviews.save(finished);draft=finished;extensionLast=nil}
                message=l("NothingRemaining","All selected phases already have saved results. Nothing was sent.")+planDetails
                return
            }
            confirmSend=true
        }catch{message=error.localizedDescription}
    }
    private func start(){
        guard locked,!busy,foreground,actuallyForeground,readyForChosenMode,let row,row.analysisIdentity==consentIdentity else{return}
        do {
            if let offlineScope {guard row.id==offlineScope.connection,usesNewLocalWorkflow,!automatic,draft?.autoRunID==nil else{throw AIAnalysisError.stale}}
            if automatic || draft?.autoRunID != nil {try verifyAutomaticLegacyOverlap(try reviews.load(novelID))}
            let initial:AIBatchDraft
            if draft != nil {guard let saved=try reviews.load(novelID),saved.identityHash==AIAnalysisSnapshot.digest(row.analysisIdentity),saved.connectionID==row.id.uuidString else{throw AIAnalysisError.stale}
                if saved.autoRunID==nil {
                    let activeRule=try rule()
                    var current=try (saved.rebasedReview(rule:activeRule,load:inputLoad) ?? saved).extending(to:extensionLast ?? saved.last)
                    if requestingAdditional,let furtherMode {
                        if furtherMode == .dialogue,current.inferenceDictionary.isEmpty{throw AIAnalysisError.dialogueOnlyNoCharacters}
                        current=try current.addingOnePagePhase(furtherMode)
                    }
                    try current.validateSpeakerOnlyCast()
                    guard let reviewedBatch,current.pages==reviewedBatch.pages,current.last==reviewedBatch.last,
                          try planFor(current,rule:activeRule)==previewPlan else{throw AIAnalysisError.stale}
                    if let previewPlan{try rejectOverlappingSingleDrafts(previewPlan)}
                    try reviews.save(current);initial=current;extensionLast=nil
                }else{initial=saved}
                draft=initial
            }
            else{var value=try AIBatchDraft.begin(first:first,last:last,source:inputLoad(first),rule:rule(),connectionID:row.id.uuidString,identity:row.analysisIdentity,automatic:automatic,phases:phases,onePageEntry:first==last && !automatic)
                value.localPendingRunID=reviewedBatch?.localPendingRunID
                try value.validateSpeakerOnlyCast()
                if !automatic {
                    guard let reviewedBatch,value.pages==reviewedBatch.pages,try planFor(value,rule:rule())==previewPlan else{throw AIAnalysisError.stale}
                }
                if !automatic,let previewPlan{try rejectOverlappingSingleDrafts(previewPlan)}
                if automatic{guard !ordinaryCloud,autoApply != nil,let autoBegin else{throw AIAnalysisError.stale};try autoBegin(value)};initial=value;try reviews.save(initial);draft=initial}
            let client:AITextCompleting
            if let offlineScope {client=offlineScope.client}
            else {client=try AIConfiguredAnalysisClient(store:store,id:row.id,chatGPT:chatGPT,compatible:compatible)}
            if initial.autoRunID != nil {guard !ordinaryCloud,!autoCancelled,let status=try autoStatus?(initial),!status.1 else{throw AIAnalysisError.stale}}
            try initial.validateCurrent(rule:rule(),load:inputLoad);message="";autoReviewPending=initial.autoRunID==nil && initial.localPendingRunID==nil
            let applyAutomatically=autoApply
            let ownRun=initial.localPendingRunID
            let sessionLoad:(Int)throws->AIAnalysisSnapshot={chapter in
                if let ownRun,let localLoad{return try localLoad(chapter,ownRun)}
                return try load(chapter)
            }
            session.start(initial,load:sessionLoad,rule:rule,client:client,context:row.effectiveCapacity().context,failureLog:offlineScope?.diagnostics,keepAwake:offlineScope==nil,phaseAlreadySaved:{source,mode in
                ownRun != nil ? (try localReceipt?(source,mode) ?? false):false
            },checkpoint:{value in
                try reviews.save(value);draft=value
                if ownRun != nil,value.completedPages>0 {
                    guard let publishLocal else{throw AIAnalysisError.stale}
                    try publishLocal(value);refreshLocalList()
                };if value.autoRunID != nil{guard let applyAutomatically else{throw AIAnalysisError.stale};autoApplied=try applyAutomatically(value)}},complete:{value in
                if ownRun != nil {
                    do{try reviews.discard(novelID);draft=nil;refreshLocalList();message=l("LocalPendingReady","Results are active for playback and pending review.")}catch{message=error.localizedDescription}
                    return
                }
                draft=value;message=value.autoRunID==nil ? l("Ready","Review candidates before confirming."):l("AutoDone","Automatic application finished.");Task{@MainActor in showPendingReview()}},failed:{error in message=session.progress+"\n"+AIChatGPTConnection.errorMessage(error);if let reset=(error as? AIAnalysisFailureContext)?.resetDate{message += "\n"+NSLocalizedString("IrodoriL10n_Estimated_availability",value:"Estimated availability: ",comment:"")+reset.formatted(date:.abbreviated,time:.shortened)};if let saved=try? reviews.load(novelID){draft=saved};Task{@MainActor in showPendingReview()}})
        }catch{message=error.localizedDescription}
    }
    private func finish(){
        guard offlineScope==nil,locked,!busy,pageReview==nil else{return}
        do {
            guard let latest=try reviews.load(novelID),latest.completedPages>0,let reviewCommitted else{throw AIAnalysisError.stale}
            let (result,next)=try AIBatchReviewAdoption.adopt(latest,store:reviews,rule:rule,load:load,apply:apply,committed:reviewCommitted)
            draft=next
            message=String(format:l("Saved","Saved %d new characters and %d assignments."),result.newPeople,result.assignments)
            if let next{message += "\n"+String(format:l("StartRemaining","Resume explicitly from page %d."),next.first)}
        }catch{draft=try? reviews.load(novelID);message=error.localizedDescription}
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Off by default. Only a separately supplied synthetic fixture creates it.
@available(iOS 16, *)
@MainActor final class AIBatchOfflinePendingPreview {
    final class BlockedTransport:AIConnectionHTTP,AIConnectionBrowser {
        func send(_ request:URLRequest)async throws->(Data,Int){throw AIAnalysisError.noConnection}
        func authorize(makeURL:@escaping(URL)throws->URL)async throws->[URLQueryItem]{throw AIAnalysisError.noConnection}
        func cancel(){}
    }
    final class Provider:AITextCompleting {
        let personID:String
        private(set) var completed=0
        var failBeforeRequest: Int?
        var extractsSyntheticPerson = false
        var usesCrossPageBirth = false
        var zeroSecondDialogue = false
        let recordsResponseBody=false
        init(personID:String){self.personID=personID}
        func complete(_ prompt:AIAnalysisPrompt)async throws->String {
            let input=try JSONSerialization.jsonObject(with:Data(prompt.user.utf8)) as? [String:Any]
            guard let page=input?["page_text"] as? String,Self.bodies.contains(page) else{throw AIAnalysisError.stale}
            if failBeforeRequest == completed {
                failBeforeRequest = nil
                throw AIAnalysisError.quota
            }
            completed+=1
            let response:[String:Any]
            if let targets=input?["targets"] as? [[String:Any]] {
                let selected = usesCrossPageBirth ?
                    (input?["dictionary"] as? [[String: Any]])?.first(where: { $0["name"] as? String == "小桃" })?["id"] as? String : nil
                response=["assignments":targets.compactMap{row in
                    (row["quote_id"] as? String).map{["quote_id":$0,"person_id":zeroSecondDialogue && page == Self.bodies[1] ? "UNKNOWN" : (selected ?? personID)]}
                }]
            } else if usesCrossPageBirth && page.contains("小桃が来た") {
                response=["people": [["candidate_id":"new-tou","name":"小桃","evidence":"小桃が来た"]]]
            } else if extractsSyntheticPerson && page.contains("小梅が来た") {
                response=["people": [["candidate_id":"new-ko","name":"小梅","evidence":"小梅が来た"]]]
            } else {
                response=["people": [] as [[String:String]]]
            }
            return String(decoding:try JSONSerialization.data(withJSONObject:response),as:UTF8.self)
        }
        private static let bodies=AIBatchOfflinePendingPreview.bodies
    }
    static let bodies=["甲は言った。「一つ目」 次郎。「手動のまま」小桃が来た。","甲は続けた。「二つ目」小梅が来た。"]
    let realm:Realm,novelID:String,reviews:AIBatchReviewStore,client:Provider
    let store:AIConnectionStore,connection:UUID,diagnostics:AIResponseLogStore
    private let chat:AIChatGPTConnection,compatible:AICompatibleConnection
    private let authoredFixture: IsolatedCurrentStateFixture?

    init(directory:URL, managedAuthored: Bool = false, wireRun: UUID? = nil, trialDirectory: URL? = nil, reopenTrial: Bool = false)throws {
        guard !reopenTrial || trialDirectory != nil else {throw AIAnalysisError.stale}
        #if !KOTO_OFFLINE_PENDING_PREVIEW
        guard trialDirectory == nil else {throw AIAnalysisError.stale}
        #endif
        guard trialDirectory == nil || (managedAuthored && wireRun != nil) else {throw AIAnalysisError.stale}
        guard directory.isFileURL,
              directory.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
                FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path,
              !FileManager.default.fileExists(atPath:directory.path) else{throw AIAnalysisError.stale}
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        let id=UUID(),novelID=wireRun.map { "synthetic-current-wire-" + $0.uuidString } ?? ("synthetic-offline-"+id.uuidString)
        self.novelID=novelID
        let base = try Realm(configuration:.init(inMemoryIdentifier:id.uuidString,schemaVersion:RealmUtil.currentSchemaVersion))
        if managedAuthored {
            let types = base.schema.objectSchema.compactMap { $0.objectClass as? ObjectBase.Type } +
                [AIReviewBodyAuthorityRecord.self, AIReviewCurrentAssignmentRecord.self]
            let fixture: IsolatedCurrentStateFixture
            #if KOTO_OFFLINE_PENDING_PREVIEW
            if let trialDirectory { fixture = try IsolatedCurrentStateFixture(objectTypes:types,trialDirectory:trialDirectory,reopen:reopenTrial) }
            else { fixture = try IsolatedCurrentStateFixture(objectTypes:types) }
            #else
            fixture = try IsolatedCurrentStateFixture(objectTypes:types)
            #endif
            authoredFixture = fixture
            realm = try fixture.open()
        } else { authoredFixture = nil; realm = base }
        let p=RealmManualDialoguePerson(),q=RealmManualDialoguePerson()
        let book=RealmNovel();book.novelID=novelID;book.title="Offline synthetic review";book.type = .UserCreated
        book.dialogueDetectionRuleRaw=DialogueDetectionRule.japanese.rawValue
        book.m_lastChapterStoryID=RealmStoryBulk.CreateUniqueID(novelID:novelID,chapterNumber:2)
        p.novelID=novelID;p.name="甲";q.novelID=novelID;q.name="次郎"
        if reopenTrial {
            let allowsRetiredSeed=IsolatedCurrentPersonMerge.isSelected(realm,novel:novelID)
            guard let known=realm.objects(RealmManualDialoguePerson.self).first(where:{$0.novelID==novelID && $0.name=="甲" && (!$0.isDeleted || allowsRetiredSeed) && $0.aiReviewState.isEmpty}) else {throw AIAnalysisError.stale}
            client=Provider(personID:known.id)
        } else {client=Provider(personID:p.id)}
        reviews=AIBatchReviewStore(directory:directory.appendingPathComponent("reviews",isDirectory:true))
        diagnostics=AIResponseLogStore(file:directory.appendingPathComponent("diagnostics.json"),responseRecording:{_ in false},
            successRecording:{_ in false},successfulRequestRecording:{_ in false})
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets())
        self.store=store
        let connection=try store.addCompatible(baseURL:"https://offline-preview.invalid",key:"",context:16_000)
        self.connection=connection
        var row=try store.record(connection)
        row.models=[.init(id:"offline-fixture",name:"Offline fixture",efforts:[])]
        row.modelID="offline-fixture";row.status = .connected;try store.update(row)
        let transport=BlockedTransport()
        chat=AIChatGPTConnection(store:store,http:transport,browser:transport)
        compatible=AICompatibleConnection(store:store,http:transport)
        if reopenTrial {return}
        try realm.write {
            realm.add(book);realm.add([p,q])
            for (offset,body) in Self.bodies.enumerated() {
                RealmStoryBulk.SetStoryWith(realm:realm,story:.init(url:"",subtitle:"",content:body,novelID:novelID,chapterNumber:offset+1,downloadDate:Date(timeIntervalSince1970:0)))
            }
            guard let manual=ManualDialogueDetector.candidates(Self.bodies[0],rule:.japanese).last else{throw AIAnalysisError.stale}
            guard !managedAuthored else { return }
            let a=RealmManualDialogueAssignment()
            a.novelID=novelID;a.chapterNumber=1;a.contentHash=ManualDialogueDetector.hash(Self.bodies[0])
            a.location=manual.range.location;a.length=manual.range.length;a.kind="person";a.personID=q.id
            realm.add(a)
        }
        if managedAuthored {
            for (index, body) in Self.bodies.enumerated() {
                let head = AIAnalysisRealmStore.IsolatedBodyRetirement.Head(page: .init(novelID: novelID, chapter: index + 1,
                    contentHash: ManualDialogueDetector.hash(body), ruleIdentity: DialogueDetectionRule.japanese.rawValue),
                    version: 1, token: UUID())
                let authority = try AIAnalysisRealmStore.IsolatedBodyRetirement(realm: realm, authorizedHead: head)
                try AIAnalysisRealmStore.IsolatedAuthoredEnrollment.enroll(authority, head: head)
            }
            guard let manual = ManualDialogueDetector.candidates(Self.bodies[0], rule: .japanese).last else { throw AIAnalysisError.stale }
            try realm.write {
                try ManualDialogueStore.setDialogueRanges(realm: realm, novelID: novelID, chapter: 1,
                    hash: ManualDialogueDetector.hash(Self.bodies[0]), ranges: [manual.range], kind: "person", personID: q.id, speakerID: "")
            }
        }
    }

    func snapshot(_ chapter:Int,run:String?=nil)throws->AIAnalysisSnapshot {
        try AIAnalysisRealmStore.snapshot(realm:realm,novelID:novelID,chapter:chapter,excludingPendingRunID:run)
    }
    func rule()throws->String {try AIAnalysisRealmStore.batchRule(realm:realm,novelID:novelID)}
    func saved(_ snapshot:AIAnalysisSnapshot,mode:AIAnalysisMode)throws->Bool {
        guard snapshot.novelID==novelID else{throw AIAnalysisError.stale}
        return AIAnalysisRealmStore.hasPendingPhase(realm:realm,snapshot:snapshot,rule:try rule(),mode:mode)
    }
    func publish(_ draft:AIBatchDraft)throws {
        guard draft.novelID==novelID,draft.localPendingRunID != nil else{throw AIAnalysisError.stale}
        try realm.write{try AIAnalysisRealmStore.materializeIsolatedPending(realm:realm,draft:draft)}
    }
    func settle(_ chapter:Int,accept:Bool)throws {
        guard (1...2).contains(chapter) else{throw AIAnalysisError.stale}
        try realm.write{try AIAnalysisRealmStore.settleIsolatedPending(realm:realm,novelID:novelID,chapters:[chapter],accept:accept)}
    }
    func pageView(_ page:Int)->AIBatchAnalysisView {
        AIBatchAnalysisView(novelID:novelID,initialChapter:page,lastChapter:2,store:store,chatGPT:chat,compatible:compatible,
            load:{try self.snapshot($0)},rule:{try self.rule()},apply:{_ in throw AIAnalysisError.stale},
            localLoad:{try self.snapshot($0,run:$1)},localReceipt:{try self.saved($0,mode:$1)},
            publishLocal:{try self.publish($0)},localReviewChapters:{
                AIAnalysisRealmStore.pendingReviewChapters(realm: self.realm, novel: self.novelID)
            },settleLocal:{try self.settle($0,accept:$1)},reviews:reviews,offlineScope:.init(client:client,connection:connection,diagnostics:diagnostics))
    }

    func makeOrdinaryPreview()throws->ManualDialogueViewController {
        guard let screen=ManualDialogueViewController.makeIsolatedPreview(realm:realm,novelID:novelID) else{throw AIAnalysisError.stale}
        screen.isolatedOfflineBatchEntry={[weak screen,self] in
            guard let screen,let nav=screen.navigationController else{return}
            nav.pushViewController(UIHostingController(rootView:self.pageView(screen.chapterNumber)),animated:true)
        }
        return screen
    }
}
#endif

@available(iOS 16, *)
@MainActor struct AIAnalysisFailureLogView:View {
    let failure:AIAnalysisFailure
    var store:AIResponseLogStore = .shared
    @State private var record:AIResponseLog?
    var body:some View {
        Group {
            if let record {AIResponseLogDetailView(record:record)}
            else {Text(NSLocalizedString("AIFailure_LogUnavailable",value:"The log for this request was not saved or has been deleted.",comment:"")).padding().accessibilityIdentifier("AIAnalysisFailureLogUnavailable")}
        }.navigationTitle(NSLocalizedString("IrodoriL10n_AI_validation_failure_log",value:"AI request diagnostic log",comment:""))
        .onAppear {record=failure.savedLog(in:(try? store.load()) ?? [])}
    }
}

#if DEBUG && targetEnvironment(simulator)
@available(iOS 16, *)
@MainActor enum AIAnalysisUIFixture {
    final class HTTP:AIConnectionHTTP {
        func send(_ request:URLRequest)async throws->(Data,Int) {
            if request.url!.path.hasSuffix("/api/v1/models"){
                if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingCapacity"){return(try JSONSerialization.data(withJSONObject:["models":[["key":"fixture-model","type":"llm","max_context_length":262144,"loaded_instances":[["id":"fixture-model","config":["context_length":32768]]]]]]),200)}
                return(Data(),404)
            }
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueBatchFast"){await Task.yield()}
            else{try await Task.sleep(nanoseconds:ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingModalHold") ? 30_000_000_000 : ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingSlow") ? 8_000_000_000 : 1_500_000_000)}
            if request.url!.path.hasSuffix("/models"){return(try JSONSerialization.data(withJSONObject:["data":[["id":"fixture-model"]]]),200)}
            let flags=ProcessInfo.processInfo.arguments
            if flags.contains("-AIAnalysisTestingFailureQuota"){throw AIAnalysisFailureContext(underlying:AIAnalysisError.quota,resetDate:flags.contains("-AIAnalysisTestingResetDate") ? Date(timeIntervalSince1970:2_000_000_000) : nil)}
            if flags.contains("-AIAnalysisTestingFailureSafety"){throw AIPCCError.guardrailViolation}
            if flags.contains("-AIAnalysisTestingFailureNetwork"){throw URLError(.notConnectedToInternet)}
            let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            let messages=body["messages"] as! [[String:String]],input=try JSONSerialization.jsonObject(with:Data(messages.last!["content"]!.utf8)) as! [String:Any]
            if flags.contains("-ManualDialogueBatchPauseAtSecond"),(input["page_text"] as? String)?.contains("ページを切り替えました")==true {throw AIAnalysisError.quota}
            var result:[String:Any]
            if let targets=input["targets"] as? [[String:Any]] {
                var rows = targets.map { ["quote_id": $0["quote_id"] as! String, "person_id": flags.contains("-AIAnalysisTestingUnknown") ? "UNKNOWN" : "p-a"] }
                if flags.contains("-ManualDialogueBatchMergeFixture"),let body=input["page_text"] as? String,let dictionary=input["dictionary"] as? [[String:Any]],let name=["次郎太","太次郎","次郎"].first(where:{body.contains($0+"が登場")}),let person=dictionary.first(where:{$0["name"] as? String==name})?["id"] as? String {rows=targets.map{["quote_id":$0["quote_id"] as! String,"person_id":person]}}
                if flags.contains("-ManualDialogueAICompletion"), !flags.contains("-ManualDialogueBatchFixture"), let last = rows.last {
                    rows.append(["quote_id": last["quote_id"]!, "person_id": "p-b"])
                }
                result = ["assignments": rows]
            }
            else if flags.contains("-ManualDialogueOnePagePeopleFixture"){result=["people":[["candidate_id":"p0","name":"Synthetic A","evidence":"Synthetic Aは答えた"]]]}
            else if flags.contains("-ManualDialogueBatchFixture") {let names=flags.contains("-ManualDialogueBatchMergeFixture") ? ["次郎太","太次郎","次郎"]:["次郎"];let name=names.first{(input["page_text"] as? String ?? "").contains($0+"が登場")};result=["people":name.map{[["candidate_id":"p0","name":$0,"evidence":$0+"が登場"]]} ?? []]}
            else if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingMultiplePeople") {result=["people":[["candidate_id":"p0","name":"言った","evidence":"花子は言った"],["candidate_id":"p1","name":"答えた","evidence":"太郎は答えた"],["candidate_id":"p2","name":"笑った","evidence":"花子は笑った"]]]}
            else {let alias=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingAliases");result=["people":[["candidate_id":"p0","name":alias ? "花ちゃん" : "花子","evidence":alias ? "花ちゃんは言った" : "花子は言った"]]]}
            if let voices=input["voice_candidates"] as? [[String:Any]],let id=voices.first?["candidate_id"] as? String,let people=result["people"] as? [[String:Any]] {
                result["people"]=people.map{item in var row=item;row["voice_candidate_id"]=id;row["voice_reason"]=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingEmptyVoiceReason") ? "":"落ち着いた声という属性を参考にした試験用推薦";return row}
            }
            if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingFailureEvidence") {result=["people":[["candidate_id":"p0","name":"太郎","evidence":"花子は言った"]]]}
            let text=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingFailureFormat") ? "synthetic invalid JSON" : String(decoding:try JSONSerialization.data(withJSONObject:result),as:UTF8.self)
            return(try JSONSerialization.data(withJSONObject:["model":"fixture-model","choices":[["finish_reason":"stop","message":["content":text]]]]),200)
        }
    }
    final class SilentAudition:SpeakerAuditionOperating {
        let complete:()->Void
        var task:Task<Void,Never>?
        init(_ complete:@escaping()->Void){self.complete=complete}
        func start(){task=Task{try? await Task.sleep(nanoseconds:30_000_000_000);if !Task.isCancelled{complete()}}}
        func stop(){task?.cancel();task=nil}
    }
    final class Browser:AIConnectionBrowser {
        func authorize(makeURL:@escaping(URL)throws->URL)async throws->[URLQueryItem]{throw CancellationError()}
        func cancel(){}
    }
    static func root()->UIViewController {
        let fixtureDirectory=FileManager.default.temporaryDirectory.appendingPathComponent("AIReviewUIFixture")
        if !ProcessInfo.processInfo.arguments.contains("-AIReviewTestingRetain"){try? FileManager.default.removeItem(at:fixtureDirectory)}
        let store=AIConnectionStore(file:fixtureDirectory.appendingPathComponent("connections.json"),secrets:AIMemorySecrets()),http=HTTP()
        if store.records.isEmpty && !ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingNoConnection") {
            let id=try! store.addCompatible(baseURL:"http://127.0.0.1:1234",key:"")
            var row=try! store.record(id);row.models=[.init(id:"fixture-model",name:"検証モデル",efforts:[])];row.modelID="fixture-model";row.status = .connected;try! store.update(row)
        }
        let chat=AIChatGPTConnection(store:store,http:http,browser:Browser()),compatible=AICompatibleConnection(store:store,http:http)
        let mode:AIAnalysisMode=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingPeople") ? .people : .dialogue
        let navigation=UINavigationController()
        RealmUtil.Write{realm in
            for id in ["fixed-voice","other-fixed-voice"] where realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:id)==nil {let setting=RealmSpeakerSetting();setting.name=id;setting.type="AVSpeechSynthesizer";realm.add(setting)}
        }
        var voicePool:[SpeakerAICandidate]=[]
        if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingVoiceRecommendations") {
            RealmUtil.Write{realm in
                for index in 0..<2 {
                    let setting=RealmSpeakerSetting();setting.name="synthetic-ai-voice-\(index)";setting.displayName="試験の声\(index+1)";setting.type="AVSpeechSynthesizer";setting.aiVoiceFeatures="落ち着いた声";setting.aiVoiceCandidate=true;setting.aiVoiceBinding=SpeakerAIProfile.binding(setting)
                    realm.add(setting,update:.modified);voicePool.append(SpeakerAICandidate(setting))
                }
            }
        }
        var loadCount=0
        let screen=AIAnalysisView(novelID:"synthetic-ui",chapter:2,mode:mode,onFinished:ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingNavigation") ? {[weak navigation] in navigation?.popToRootViewController(animated:true)} : nil,addPerson:{raw in
            let name=try CharacterAliases.name(raw),file=fixtureDirectory.appendingPathComponent("added-people.json")
            var values=(try? JSONDecoder().decode([AIAnalysisPerson].self,from:Data(contentsOf:file))) ?? []
            let person=AIAnalysisPerson(id:UUID().uuidString,name:name,speakerID:"");values.append(person)
            try JSONEncoder().encode(values).write(to:file,options:.atomic);return person
        },reviews:AIDialogueReviewStore(directory:FileManager.default.temporaryDirectory.appendingPathComponent("AIReviewUIFixture")),store:store,chatGPT:chat,compatible:compatible,audition:SpeakerAuditionSession(factory:{_,_,complete in SilentAudition(complete)},beforeStart:{}),failurePresentation:ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingInlineFailures") ? .inline : .modal,onChoosePage:{[weak navigation] in navigation?.popToRootViewController(animated:true)},load:{chapter in
            loadCount+=1
            let text=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingLongPreview") ? (0..<36).map{"花子は言った。「人工の確認用セリフ\($0)です。画面をスクロールして保存通知を確認します。」"}.joined(separator:"\n") : "花子は言った。「こんにちは」\n太郎は答えた。「おはよう」\n花子は笑った。「またね」"
            let body=ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingNoQuotes") ? "人工の地の文だけです。" : ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingAliases") ? text.replacingOccurrences(of:"花子",with:"花ちゃん") : text
            let ranges=ManualDialogueDetector.candidates(body).map(\.range)
            var additions=(try? JSONDecoder().decode([AIAnalysisPerson].self,from:Data(contentsOf:fixtureDirectory.appendingPathComponent("added-people.json")))) ?? []
            if ProcessInfo.processInfo.arguments.contains("-AIReviewTestingAddedPerson"){additions.append(.init(id:"p-c",name:"次郎",speakerID:""))}
            let people:[AIAnalysisPerson]=[.init(id:"p-a",name:"花子",speakerID:ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingExistingVoiceUnset") ? "":ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingVoiceRecommendations") ? "synthetic-missing-voice":"fixed-voice"),.init(id:"p-b",name:"太郎",speakerID:"other-fixed-voice")]+additions
            return try .init(novelID:"synthetic-ui",chapter:chapter,content:body+(ProcessInfo.processInfo.arguments.contains("-AIReviewTestingChangedBody") ? "\n人工の本文変更" : ""),people:people,ranges:ranges,protectedRanges:Set(ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingAllAssigned") || (ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingAssignedBeforeSend") && loadCount>1) ? ranges : Array(ranges.prefix(1))),existingSpeakers:ranges.first.map{[$0:AIReviewSpeaker(key:"person:p-a",name:"花子")]} ?? [:],voiceCandidates:voicePool,voiceOnlyPersonIDs:mode == .people ? RealmUtil.RealmBlock{AIAnalysisRealmStore.voiceOnlyPersonIDs(in:people,realm:$0)}:nil)
        },apply:{_,_,selected,merge in mode == .people ? AIAnalysisApplySummary(newPeople:selected.filter{merge[$0]?.isEmpty != false}.count,aliases:selected.filter{merge[$0]?.isEmpty == false && merge[$0]?.hasPrefix("voice:") != true}.count,voices:selected.filter{merge[$0]?.hasPrefix("voice:") == true}.count) : AIAnalysisApplySummary(assignments:selected.count)})
        let host=UIHostingController(rootView:screen)
        if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingNavigation") {
            let destination=UIViewController();destination.title=mode == .people ? "人物・声" : "人物・セリフ";destination.view.backgroundColor = .systemBackground
            navigation.setViewControllers([destination,host],animated:false)
        } else{navigation.setViewControllers([host],animated:false)}
        if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingDark"){navigation.overrideUserInterfaceStyle = .dark};return navigation
    }
}
#endif

/// Saving name/aliases stays separate from the explicitly confirmed merge and deletion actions.
struct ManualCharacterEditor: View {
    @State private var name: String
    @State private var aliases: String
    @State private var error: String?
    let save: (String,[String]) throws -> Void
    let merge:(()->Void)?,remove:(()->Void)?
    let nameEditingEnabled:Bool
    init(name:String,aliases:[String],save:@escaping(String,[String])throws->Void,merge:(()->Void)?=nil,remove:(()->Void)?=nil,nameEditingEnabled:Bool=true) {
        _name=State(initialValue:name);_aliases=State(initialValue:aliases.joined(separator:"\n"));self.save=save;self.merge=merge;self.remove=remove;self.nameEditingEnabled=nameEditingEnabled
    }
    var body: some View {
        Form {
            Section(header:Text(NSLocalizedString("IrodoriL10n_Character_name", value: "Character name", comment: "Irodori and AI interface"))){TextField(NSLocalizedString("IrodoriL10n_Character_name", value: "Character name", comment: "Irodori and AI interface"),text:$name).disabled(!nameEditingEnabled).accessibilityIdentifier("ManualCharacterName")}
            Section(header:Text(NSLocalizedString("IrodoriL10n_Aliases", value: "Aliases", comment: "Irodori and AI interface")),footer:Text(NSLocalizedString("IrodoriL10n_One_per_line_Empty_lines_are_ignored_Duplicate_aliases_are_combined", value: "One per line. Empty lines are ignored. Duplicate aliases are combined, and aliases identical to the character's name are not saved. Voice and dialogue assignments do not change.", comment: "Irodori and AI interface"))) {
                TextEditor(text:$aliases).disabled(!nameEditingEnabled).frame(minHeight:180).accessibilityLabel(NSLocalizedString("IrodoriL10n_Aliases_one_per_line", value: "Aliases (one per line)", comment: "Irodori and AI interface")).accessibilityIdentifier("ManualCharacterAliases")
            }
            if merge != nil || remove != nil {Section(footer:Text(NSLocalizedString("IrodoriL10n_Unsaved_name_and_alias_edits_on_this_screen_are_not_used_for_merging", value: "Unsaved name and alias edits on this screen are not used for merging or deletion.", comment: "Irodori and AI interface"))){if let merge{Button(NSLocalizedString("IrodoriL10n_Merge_into_another_character", value: "Merge into another character…", comment: "Irodori and AI interface"),action:merge).accessibilityIdentifier("ManualCharacterMerge")};if let remove{Button(NSLocalizedString("IrodoriL10n_Delete_character", value: "Delete character…", comment: "Irodori and AI interface"),role:.destructive,action:remove).accessibilityIdentifier("ManualCharacterDelete")}}}
        }.navigationTitle(NSLocalizedString("IrodoriL10n_Edit_character_name_and_aliases", value: "Edit character name and aliases", comment: "Irodori and AI interface"))
            .navigationBarItems(trailing:Button(NSLocalizedString("IrodoriL10n_Save", value: "Save", comment: "Irodori and AI interface")) {
                do{try save(name,aliases.components(separatedBy:.newlines).filter{!$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty})}
                catch{self.error=error.localizedDescription}
            }.accessibilityIdentifier("ManualCharacterSave").opacity(nameEditingEnabled ? 1 : 0).disabled(!nameEditingEnabled).accessibilityHidden(!nameEditingEnabled))
            .alert(isPresented:Binding(get:{error != nil},set:{if !$0{error=nil}})) {
                Alert(title:Text(NSLocalizedString("IrodoriL10n_Not_saved", value: "Not saved", comment: "Irodori and AI interface")),message:Text(error ?? ""),dismissButton:.default(Text("OK")){error=nil})
            }
    }
}


/// Uses the manual editor's text-view accessibility/scrolling core and character palette.
/// Labels are display-only; apply always uses the immutable snapshot's original UTF-16 ranges.
struct AIQuoteReviewText:UIViewRepresentable {
    let document:AIQuoteReviewDocument
    let novelID:String,personKeys:Set<String>,disabled:Bool
    let toggle:(String)->Void
    let edit:(String)->Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sizeCategory) private var sizeCategory
    func makeCoordinator()->Coordinator{Coordinator(self)}
    func makeUIView(context:Context)->ManualDialogueTextView {
        let view=ManualDialogueTextView();view.isEditable=false;view.isSelectable=false;view.alwaysBounceVertical=true
        view.textContainerInset=UIEdgeInsets(top:12,left:12,bottom:24,right:12);view.adjustsFontForContentSizeCategory=true
        view.accessibilityIdentifier="AIQuoteReviewText"
        view.addGestureRecognizer(UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.tap(_:))))
        view.didLayout={[weak coordinator=context.coordinator,weak view] in if let view{coordinator?.accessibility(view)}}
        return view
    }
    func updateUIView(_ view:ManualDialogueTextView,context:Context) {
        let previous=context.coordinator.parent.document
        let offset=view.contentOffset
        let visible=view.layoutManager.characterRange(forGlyphRange:view.layoutManager.glyphRange(forBoundingRect:CGRect(origin:offset,size:view.bounds.size).offsetBy(dx:-view.textContainerInset.left,dy:-view.textContainerInset.top),in:view.textContainer),actualGlyphRange:nil)
        let anchor=previous.entries.first{NSIntersectionRange($0.displayRange,visible).length>0}
        func top(_ range:NSRange)->CGFloat {
            let safe=NSIntersectionRange(range,NSRange(location:0,length:view.textStorage.length))
            guard safe.length>0 else{return 0}
            return view.layoutManager.boundingRect(forGlyphRange:view.layoutManager.glyphRange(forCharacterRange:safe,actualCharacterRange:nil),in:view.textContainer).minY
        }
        let anchorTop=anchor.map{top($0.labelRange)}
        context.coordinator.parent=self
        let key=ManualDialogueVisualStyle.colorPreferenceKey(novelID:novelID)
        let old=UserDefaults.standard.dictionary(forKey:key) as? [String:Int] ?? [:]
        let slots=ManualDialogueVisualStyle.slots(keys:personKeys.union(document.entries.compactMap(\.speakerKey)),preserving:old)
        if slots != old{UserDefaults.standard.set(slots,forKey:key)}
        let paragraph=NSMutableParagraphStyle();paragraph.lineSpacing=3
        let text=NSMutableAttributedString(string:document.text,attributes:[.font:UIFont.preferredFont(forTextStyle:.body),.foregroundColor:UIColor.label,.paragraphStyle:paragraph])
        for entry in document.entries {
            let colors=ManualDialogueVisualStyle.colors(slot:entry.speakerKey.flatMap{slots[$0]},status:entry.speakerKey==nil ? "unassigned" : "person",background:.systemBackground,foreground:.label,traits:view.traitCollection)
            text.addAttributes([.backgroundColor:colors.fill,.foregroundColor:colors.text],range:entry.bodyRange)
            text.addAttributes([.font:UIFont.preferredFont(forTextStyle:.subheadline),.foregroundColor:UIColor.label],range:entry.labelRange)
            if let range=entry.editRange{text.addAttributes([.foregroundColor:UIColor.systemBlue,.underlineStyle:NSUnderlineStyle.single.rawValue],range:range)}
            if entry.accepted{text.addAttribute(.underlineStyle,value:NSUnderlineStyle.double.rawValue,range:entry.bodyRange)}
        }
        UIView.performWithoutAnimation {
            // Updating textStorage avoids UITextView's full setter resetting its selection/scroll.
            view.textStorage.setAttributedString(text);view.backgroundColor = .systemBackground
            view.layoutManager.ensureLayout(for:view.textContainer);view.layoutIfNeeded()
            var target=offset
            if let anchor,let anchorTop,let updated=document.entries.first(where:{$0.id==anchor.id}) {target.y += top(updated.labelRange)-anchorTop}
            let minimum = -view.adjustedContentInset.top
            target.y=min(max(minimum,target.y),max(minimum,view.contentSize.height-view.bounds.height+view.adjustedContentInset.bottom))
            view.setContentOffset(target,animated:false)
        }
        context.coordinator.accessibility(view)
    }
    final class Coordinator:NSObject {
        var parent:AIQuoteReviewText
        init(_ parent:AIQuoteReviewText){self.parent=parent}
        @objc func tap(_ gesture:UITapGestureRecognizer) {
            guard !parent.disabled,let view=gesture.view as? UITextView else{return}
            let point=gesture.location(in:view),local=CGPoint(x:point.x-view.textContainerInset.left,y:point.y-view.textContainerInset.top)
            let index=view.layoutManager.characterIndex(for:local,in:view.textContainer,fractionOfDistanceBetweenInsertionPoints:nil)
            if let entry=parent.document.entries.first(where:{NSLocationInRange(index,$0.displayRange)}) {
                if let range=entry.editRange,NSLocationInRange(index,range){parent.edit(entry.id)}
                else if entry.selectable{parent.toggle(entry.id)}
            }
        }
        func accessibility(_ view:ManualDialogueTextView) {
            var elements:[UIAccessibilityElement]=[]
            let body=UIAccessibilityElement(accessibilityContainer:view);body.accessibilityLabel=NSLocalizedString("IrodoriL10n_Text_2617ab", value: "Text", comment: "Irodori and AI interface");body.accessibilityValue=parent.document.source;body.accessibilityTraits = .staticText;body.accessibilityIdentifier="AIReviewOriginalBody"
            body.accessibilityFrameInContainerSpace=CGRect(x:12,y:12,width:max(1,view.bounds.width-24),height:24);elements.append(body)
            let visible=CGRect(origin:view.contentOffset,size:view.bounds.size).insetBy(dx:0,dy:-100)
            let glyphs=view.layoutManager.glyphRange(forBoundingRect:visible.offsetBy(dx:-view.textContainerInset.left,dy:-view.textContainerInset.top),in:view.textContainer)
            let characters=view.layoutManager.characterRange(forGlyphRange:glyphs,actualGlyphRange:nil)
            for entry in parent.document.entries where NSIntersectionRange(entry.displayRange,characters).length>0 {
                let element=AIQuoteReviewElement(accessibilityContainer:view)
                element.accessibilityIdentifier="AIQuote-"+entry.id
                element.accessibilityLabel=entry.caption+"。"+(parent.document.source as NSString).substring(with:entry.sourceRange)
                element.accessibilityValue=entry.accepted ? NSLocalizedString("IrodoriL10n_Accept", value: "Accept", comment: "Irodori and AI interface") : entry.selectable ? NSLocalizedString("IrodoriL10n_Not_accepted", value: "Not accepted", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Protected", value: "Protected", comment: "Irodori and AI interface")
                element.accessibilityTraits = entry.accepted ? [.button,.selected] : .button
                if !entry.selectable || parent.disabled{element.accessibilityTraits.insert(.notEnabled)}
                element.accessibilityHint=entry.selectable ? NSLocalizedString("IrodoriL10n_Double_tap_to_toggle_acceptance_Use_the_apply_button_to_save", value: "Double-tap to toggle acceptance. Use the apply button to save.", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Existing_assignments_and_unknown_suggestions_are_not_changed", value: "Existing assignments and unknown suggestions are not changed.", comment: "Irodori and AI interface")
                let visibleBody=NSIntersectionRange(entry.bodyRange,characters)
                let glyphRange=view.layoutManager.glyphRange(forCharacterRange:visibleBody,actualCharacterRange:nil)
                element.accessibilityFrameInContainerSpace=view.layoutManager.boundingRect(forGlyphRange:glyphRange,in:view.textContainer).offsetBy(dx:view.textContainerInset.left,dy:view.textContainerInset.top)
                element.activate={[weak self] in guard let self,!self.parent.disabled,entry.selectable else{return false};self.parent.toggle(entry.id);return true}
                elements.append(element)
                if let editRange=entry.editRange {
                    let pen=AIQuoteReviewElement(accessibilityContainer:view);pen.accessibilityLabel=NSLocalizedString("IrodoriL10n_Change_speaker_for_this_dialogue", value: "Change speaker for this dialogue", comment: "Irodori and AI interface");pen.accessibilityValue=entry.caption;pen.accessibilityIdentifier="AIQuoteEdit-"+entry.id;pen.accessibilityTraits = .button
                    if parent.disabled{pen.accessibilityTraits.insert(.notEnabled)}
                    let glyphs=view.layoutManager.glyphRange(forCharacterRange:editRange,actualCharacterRange:nil)
                    pen.accessibilityFrameInContainerSpace=view.layoutManager.boundingRect(forGlyphRange:glyphs,in:view.textContainer).offsetBy(dx:view.textContainerInset.left,dy:view.textContainerInset.top)
                    pen.activate={[weak self] in guard let self,!self.parent.disabled else{return false};self.parent.edit(entry.id);return true};elements.append(pen)
                }
            }
            view.accessibilityElements=elements
        }
    }
}
private final class AIQuoteReviewElement:UIAccessibilityElement {
    var activate:(()->Bool)?
    override func accessibilityActivate()->Bool{activate?() ?? false}
}


@available(iOS 16, *)
@MainActor struct AIResponseLogView:View {
    let connectionID:String?
    @State private var records:[AIResponseLog]=[]
    @State private var message:String?
    @State private var confirmClear=false
    @State private var copiedLogID:String?
    @State private var copyRevision=0
    var body:some View {
        List {
            Text(NSLocalizedString("AIResponse_StorageHelp",value:"Up to 30 records and 5 MiB total stay on this device. Raw responses are limited to 256 KiB each. PCC also records sent instructions and input when saving is on. Requests and responses share a 320 KiB record limit; original sizes and omissions are shown. Voice candidate IDs are kept separately. Oldest records are removed first. No sync or automatic report attachments. Headers, credentials and internal reasoning are not collected.",comment:"")).font(.footnote)
            Text(NSLocalizedString("AIEvidence_LogHelp", value: "These logs also include requests where invalid character evidence was ignored. The request may have succeeded or returned no candidates. Ordinary successful responses are logged only when “Also save successful responses” is enabled for that connection.", comment: "")).font(.footnote)
            if let message{Text(message)}
            ForEach(records.reversed()) {record in
                TabSafeNavigationLink {AIResponseLogDetailView(record:record)}
                label:{VStack(alignment:.leading){Text(record.reasonLabel+" / "+record.model).accessibilityIdentifier("AIResponseLogReason-"+record.reason);Text(record.date,style:.date).font(.caption);Text(String(record.id.prefix(8))+(record.truncated ? NSLocalizedString("IrodoriL10n_end_truncated", value: " · end truncated", comment: "Irodori and AI interface") : "")).font(.caption)}}
            }
            Button(NSLocalizedString("IrodoriL10n_Delete_displayed_logs", value: "Delete displayed logs…", comment: "Irodori and AI interface"),role:.destructive){confirmClear=true}
        }.navigationTitle(NSLocalizedString("IrodoriL10n_AI_validation_failure_logs", value: "AI request diagnostic logs", comment: "Irodori and AI interface")).onAppear{reload()}
        .alert(NSLocalizedString("IrodoriL10n_Delete_logs", value: "Delete logs?", comment: "Irodori and AI interface"),isPresented:$confirmClear){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Delete", value: "Delete", comment: "Irodori and AI interface"),role:.destructive){do{if let connectionID {try AIResponseLogStore.shared.clear(connectionID:connectionID)} else {try AIResponseLogStore.shared.clear()};reload()}catch{message=NSLocalizedString("IrodoriL10n_Could_not_delete_logs", value: "Could not delete logs.", comment: "Irodori and AI interface")}}}
    }
    private func reload(){do{records=try AIResponseLogStore.shared.load().filter{connectionID == nil || $0.connectionID==connectionID};message=records.isEmpty ? NSLocalizedString("IrodoriL10n_No_saved_failure_logs", value: "No saved diagnostic logs.", comment: "Irodori and AI interface") : nil}catch{message=NSLocalizedString("IrodoriL10n_Could_not_load_logs_The_original_file_has_not_been_changed", value: "Could not load logs. The original file has not been changed.", comment: "Irodori and AI interface")}}
}

@available(iOS 16, *)
@MainActor struct AIResponseLogDetailView:View {
    let record:AIResponseLog
    @State private var copiedLogID:String?
    @State private var copyRevision=0
    var body:some View {
ScrollView {VStack(alignment:.leading,spacing:16){Text(record.display).textSelection(.enabled);Button(NSLocalizedString("IrodoriL10n_Copy_this_log", value: "Copy this log", comment: "Irodori and AI interface")){
                    UIPasteboard.general.string=record.display
                    let wasHidden=copiedLogID != record.id
                    copiedLogID=record.id;copyRevision+=1
                    if wasHidden {UIAccessibility.post(notification:.announcement,argument:NSLocalizedString("IrodoriL10n_Copied", value: "Copied", comment: "Irodori and AI interface"))}
                }.accessibilityIdentifier("AIResponseLogCopy")}.padding()}
                .overlay(alignment:.bottom) {
                    if copiedLogID==record.id {Text(NSLocalizedString("IrodoriL10n_Copied", value: "Copied", comment: "Irodori and AI interface")).padding(.horizontal,20).padding(.vertical,10).background(.regularMaterial,in:Capsule()).padding().accessibilityIdentifier("AIResponseLogCopied").transition(.opacity)}
                }
                .animation(.easeOut(duration:0.2),value:copiedLogID)
                .task(id:copyRevision) {
                    guard copiedLogID==record.id else{return}
                    do{try await Task.sleep(nanoseconds:1_700_000_000)}catch{return}
                    copiedLogID=nil
                }
                .onDisappear{copiedLogID=nil}
                .navigationTitle(NSLocalizedString("IrodoriL10n_AI_validation_failure_log", value: "AI request diagnostic log", comment: "Irodori and AI interface"))
    }
}
