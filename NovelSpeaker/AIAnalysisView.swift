import RealmSwift
import SwiftUI

var aiForceLegacyPresentation: Bool {
    #if DEBUG && targetEnvironment(simulator)
    ProcessInfo.processInfo.arguments.contains("-AIUseLegacyPresentation")
    #else
    false
    #endif
}

// Keep the current UI on iOS 16 and later. The AI transport is independent
// of these controls, so older iPhones only need equivalent presentation.
private struct AICompatibleNavigation<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(iOS 16, *), !aiForceLegacyPresentation {
            NavigationStack(root: content)
        } else {
            NavigationView(content: content).navigationViewStyle(.stack)
        }
    }
}

struct AICompatibleLabeledContent<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    var body: some View {
        if #available(iOS 16, *), !aiForceLegacyPresentation {
            LabeledContent(title, content: content)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                content().frame(maxWidth: .infinity)
            }
        }
    }
}

extension View {
    @ViewBuilder func aiDismissKeyboardOnScroll() -> some View {
        if #available(iOS 16, *), !aiForceLegacyPresentation { scrollDismissesKeyboard(.interactively) } else { self }
    }
    @ViewBuilder func aiShowSheetDragIndicator() -> some View {
        if #available(iOS 16, *), !aiForceLegacyPresentation { presentationDragIndicator(.visible) } else { self }
    }
}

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

@MainActor struct AICompatibleSetupView:View {
    @ObservedObject var store:AIConnectionStore
    var editingID:UUID? = nil
    @Environment(\.dismiss) private var dismiss
    private enum InputField: Hashable { case name, url, key, context }
    @FocusState private var focusedInput: InputField?
    @State private var connectionName=""
    @State private var url=""
    @State private var httpKeyConsentURL:String?
    @State private var key=""
    @State private var context=""
    @State private var backend:AICompatibleBackend = .automatic
    @State private var clearKey=false
    @State private var error:String?
    init(store:AIConnectionStore,editingID:UUID?=nil) {
        self.store=store;self.editingID=editingID
        _connectionName=State(initialValue:store.suggestedCompatibleName)
    }
    var body:some View {
        AICompatibleNavigation {
            setupLayout(form)
        }
    }

    private var form: some View {
            Form {
                if editingID == nil {
                    Section("IrodoriL10n_Connection_name") {
                        TextField("IrodoriL10n_Connection_name",text:$connectionName).focused($focusedInput, equals: .name)
                            .accessibilityIdentifier("AICompatibleNewName")
                    }
                }
                Section("AICompatible_APIConnection") {
                    TextField(NSLocalizedString("IrodoriL10n_Server_URL", value: "Server URL", comment: "Irodori and AI interface"),text:$url).focused($focusedInput, equals: .url).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).accessibilityIdentifier("AICompatibleURL")
                    SecureField(editingID==nil ? NSLocalizedString("IrodoriL10n_API_key_only_if_required_by_the_server", value: "API key (only if required by the server)", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_New_API_key_leave_empty_to_keep_it_only_for_the_same_URL", value: "New API key (leave empty to keep it only for the same URL)", comment: "Irodori and AI interface"),text:$key).focused($focusedInput, equals: .key).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if editingID != nil {Toggle(NSLocalizedString("IrodoriL10n_Delete_saved_API_key", value: "Delete saved API key", comment: "Irodori and AI interface"),isOn:$clearKey)}
                    Picker(NSLocalizedString("IrodoriL10n_Server_type", value: "Server type", comment: "Irodori and AI interface"),selection:$backend){ForEach(AICompatibleBackend.allCases,id:\.self){Text($0.label).tag($0)}}.pickerStyle(.menu).accessibilityIdentifier("AICompatibleBackend")
                    AICompatibleHTTPKeyOption(urlText:url,consentURL:$httpKeyConsentURL)
                    Text("AICompatible_EndpointHelp").font(.footnote).onTapGesture { focusedInput = nil }
                }
                Section("IrodoriL10n_Context_b6fbd0") {
                    TextField(NSLocalizedString("IrodoriL10n_Fallback_context_limit_optional", value: "Fallback context limit (optional)", comment: "Irodori and AI interface"), text: $context)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedInput, equals: .context)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("AICompatibleContextFallback")
                    Text(NSLocalizedString("IrodoriL10n_The_loaded_capacity_reported_by_the_server_takes_priority_Otherwise", value: "The loaded capacity reported by the server takes priority. Otherwise this fallback is used, or 8,192 if empty. This does not change the server's load settings.", comment: "Irodori and AI interface")).font(.footnote)
                        .onTapGesture { focusedInput = nil }
                }
            }.aiDismissKeyboardOnScroll().navigationTitle(editingID == nil ? NSLocalizedString("IrodoriL10n_Add_connection", value: "Add connection", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Edit_connection", value: "Edit connection", comment: "Irodori and AI interface"))
                .onSubmit { focusedInput = nil }
                .onChange(of: backend) { _ in focusedInput = nil }
                .onAppear{if let editingID,let row=try? store.record(editingID){url=row.baseURL ?? "";httpKeyConsentURL=row.localHTTPKeyConsentURL;context=row.contextLimit.map(String.init) ?? "";backend=row.compatibleBackend}}
                .onChange(of:AICompatibleEndpoint.localHTTPKeyConsentTarget(url)){target in
                    if httpKeyConsentURL != target {httpKeyConsentURL=nil}
                }
                .operationErrorAlert($error)
                .onDisappear{key=""}
    }

    private func setupLayout<Content: View>(_ content: Content) -> AnyView {
        if #available(iOS 16, *), !aiForceLegacyPresentation {
            return modernSetupLayout(content)
        }
        return AnyView(content.safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                cancelButton
                Spacer()
                if focusedInput != nil { keyboardDoneButton }
                saveButton
            }
            .padding()
            .background(Color(uiColor: .systemBackground))
        })
    }

    @available(iOS 16, *)
    private func modernSetupLayout<Content: View>(_ content: Content) -> AnyView {
        AnyView(content.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedInput != nil {
                    Spacer()
                    keyboardDoneButton
                }
            }
            ToolbarItem(placement: .cancellationAction) { cancelButton }
            ToolbarItem(placement: .confirmationAction) { saveButton }
        })
    }

    private var keyboardDoneButton: some View {
        Button("IrodoriVoice_DismissKeyboard") { focusedInput = nil }
            .accessibilityIdentifier("AIConnectionKeyboardDone")
    }

    private var cancelButton: some View {
        Button("IrodoriL10n_Cancel") { dismiss() }
    }

    private var saveButton: some View {
        Button(editingID == nil ? "IrodoriL10n_Add" : "IrodoriL10n_Save") {
            focusedInput = nil
            do {
                let raw = context.trimmingCharacters(in: .whitespacesAndNewlines)
                let size = raw.isEmpty ? nil : Int(raw)
                guard raw.isEmpty || size != nil else { throw AIAnalysisError.contextLimit }
                let allowLocalHTTPKey = httpKeyConsentURL != nil && httpKeyConsentURL == AICompatibleEndpoint.localHTTPKeyConsentTarget(url)
                if let editingID {
                    try store.updateCompatible(editingID, baseURL: url, key: clearKey ? "" : (key.isEmpty ? nil : key),
                                               context: size, backend: backend, allowLocalHTTPKey: allowLocalHTTPKey)
                } else {
                    _ = try store.addCompatible(name: connectionName, baseURL: url, key: key,
                                                context: size, backend: backend, allowLocalHTTPKey: allowLocalHTTPKey)
                }
                key = ""
                dismiss()
            } catch { self.error = AIChatGPTConnection.errorMessage(error) }
        }.accessibilityIdentifier("AICompatibleSave")
    }
}
enum AIAnalysisFailurePresentation {case modal,inline}

/// Both analysis entry points use the same modal presentation and layout.
/// Interactive dismissal is disabled; cancellation always goes through the
/// session so that its request/idle-timer lifecycle is closed as well.
struct AIBatchProgressHistory {
    struct Entry:Identifiable {
        let page:Int,mode:AIAnalysisMode,elapsed:TimeInterval
        var id:String {"\(page)-"+mode.rawValue}
        func label()->String {
            let phase=mode == .people
                ? NSLocalizedString("AIBatch_People",value:"Character extraction",comment:"AI phase")
                : NSLocalizedString("AIBatch_Dialogue",value:"Speaker assignment",comment:"AI phase")
            return String(format:NSLocalizedString("AIBatch_ProgressHistoryEntry",value:"Page %d · %@ · %@",comment:"Completed AI phase and elapsed time"),
                          page,phase,AIBatchProgressHistory.duration(elapsed))
        }
    }
    static let limit=12
    private(set) var entries:[Entry]=[]
    mutating func record(page:Int,mode:AIAnalysisMode,elapsed:TimeInterval) {
        let entry=Entry(page:page,mode:mode,elapsed:elapsed)
        guard !entries.contains(where:{$0.id==entry.id}) else{return}
        entries.insert(entry,at:0)
        if entries.count>Self.limit {entries.removeLast()}
    }
    static func duration(_ elapsed:TimeInterval)->String {
        let seconds=elapsed.isFinite ? Int(min(Double(Int32.max),max(0,elapsed))) : 0
        return String(format:NSLocalizedString("AIBatch_ProgressDuration",value:"%d min %02d sec",comment:"AI elapsed duration"),seconds/60,seconds%60)
    }
}

@MainActor private struct AIAnalysisProgressModal:View {
    let progress:String,notice:String,cancelLabel:String
    var capacity:AIEffectiveCapacity?=nil
    var startedAtUptime:TimeInterval?=nil
    var recent:AIBatchProgressHistory?=nil
    let cancel:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(NSLocalizedString("IrodoriL10n_Contacting_AI",value:"Contacting AI",comment:"Irodori and AI interface")).font(.title2).accessibilityAddTraits(.isHeader)
            if let startedAtUptime {
                TimelineView(.periodic(from:.now,by:1)) { _ in
                    let elapsed=AIBatchProgressHistory.duration(ProcessInfo.processInfo.systemUptime-startedAtUptime)
                    Text(String(format:NSLocalizedString("AIBatch_ProgressElapsed",value:"Elapsed time: %@",comment:"Live AI elapsed time"),elapsed))
                        .monospacedDigit().accessibilityIdentifier("AIAnalysisElapsed")
                }
            }
            ScrollView {VStack(alignment:.leading,spacing:16) {
                ProgressView()
                Text(progress.isEmpty ? NSLocalizedString("IrodoriL10n_Preparing_request",value:"Preparing request…",comment:"Irodori and AI interface") : progress).accessibilityIdentifier("AIAnalysisWaitProgress")
                if let capacity {Text(String(format:NSLocalizedString("IrodoriL10n_Context",value:"Context: %@ (%@)",comment:"Irodori and AI interface"),String(describing:capacity.context),String(describing:capacity.source))).font(.footnote)}
                if let recent,!recent.entries.isEmpty {
                    Text(NSLocalizedString("AIBatch_ProgressHistoryTitle",value:"Recently completed (newest first)",comment:"AI phase history"))
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(recent.entries) { entry in
                        Text(entry.label()).font(.footnote).accessibilityIdentifier("AIAnalysisRecent-\(entry.id)")
                    }
                }
                Text(notice).font(.footnote).accessibilityIdentifier("AIAnalysisKeepOpen")
            }.frame(maxWidth:.infinity,alignment:.leading)}.accessibilityIdentifier("AIAnalysisWaiting")
            Button(action:cancel){Text(cancelLabel).frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())}.accessibilityIdentifier("AIAnalysisCancel")
        }.padding(24).interactiveDismissDisabled(true)
    }
}
#if DEBUG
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
    @State private var operationFailure:String?
    @State private var pickerFailure:String?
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
                        AIQuoteReviewText(document:review,novelID:snapshot.novelID,personKeys:Set(snapshot.people.map{"person:"+$0.id}),disabled:applied,toggle:{id in updateDraft { $0.toggle(id,document:review) }},edit:{id in do{try refreshReviewPeople();correctingQuote=result.quotes.first{$0.id==id}}catch{operationFailure=NSLocalizedString("IrodoriL10n_The_characters_or_text_changed_Speaker_changes_are_on_hold", value: "The characters or text changed. Speaker changes are on hold.", comment: "Irodori and AI interface")}})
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
            .onReceive(NotificationCenter.default.publisher(for:StorefrontFeaturePolicy.changed)){_ in
                if StorefrontFeaturePolicy.isRestricted {audition.stop();if session.running{session.cancel()}}
            }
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
                    AICompatibleNavigation {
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
                    do{try setPersonVoice(candidate.id,speakerID:id);choosingVoice=nil}catch{choosingVoice=nil;operationFailure=error.localizedDescription}
                },onCancel:{choosingVoice=nil})
            }
            .sheet(item:$correctingQuote) {quote in
                AICompatibleNavigation {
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
                                    } catch {operationFailure=AIChatGPTConnection.errorMessage(error);correctingQuote=nil}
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
                            } catch {pickerFailure=NSLocalizedString("IrodoriL10n_Could_not_add_the_character_or_save_the_draft", value: "Could not add the character or save the draft.", comment: "Irodori and AI interface")}
                        }
                    } message:{Text(NSLocalizedString("IrodoriL10n_Characters_are_saved_to_the_dictionary_immediately_Dialogue_assignme", value: "Characters are saved to the dictionary immediately. Dialogue assignments do not change until you apply them at the end.", comment: "Irodori and AI interface"))}
                    .operationErrorAlert($pickerFailure)
                    .navigationTitle(NSLocalizedString("IrodoriL10n_Change_speaker_for_this_dialogue", value: "Change speaker for this dialogue", comment: "Irodori and AI interface")).navigationBarTitleDisplayMode(.inline)
                        .toolbar{ToolbarItem(placement:.cancellationAction){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){correctingQuote=nil}}}
                }
            }
            .sheet(item:$aliasCandidate) {candidate in
                AICompatibleNavigation {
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
            .operationErrorAlert($operationFailure)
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
                do{try reviews.discard(snapshot.novelID,snapshot.chapter,mode:mode);savedReview=nil;resumeAvailable=false}catch{operationFailure=NSLocalizedString("IrodoriL10n_Assignments_were_saved_but_draft_cleanup_failed_Resuming_will_not_ad", value: "Assignments were saved, but draft cleanup failed. Resuming will not add duplicate assignments.", comment: "Irodori and AI interface");return}
                let notice=AIAnalysisApplyNotice.text(mode:mode,summary:count);message=notice;exitOnOK=true;successNotice=notice
            } catch {operationFailure=AIChatGPTConnection.errorMessage(error)}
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
                        }catch{operationFailure=error.localizedDescription}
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
            return RealmUtil.RealmBlock { realm in
                let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
                return RealmSpeakerSetting.SearchFromWith(realm: realm, name: existing.speakerID).map { SpeakerAICandidate($0, realm: realm, standardID: standardID) }
            }
        }
        return candidate.selectedVoice
    }
    private func setPersonVoice(_ id:String,speakerID:String?)throws {
        guard var saved=savedReview,saved.result.peoplePlan==nil,let index=saved.result.people.firstIndex(where:{$0.id==id}) else{throw AIAnalysisError.stale}
        let voice:SpeakerAICandidate?=try speakerID.map{target in try RealmUtil.RealmBlock{realm -> Result<SpeakerAICandidate,Error> in Result {
            guard let value=realm.object(ofType:RealmSpeakerSetting.self,forPrimaryKey:target),!value.isDeleted,SpeakerAIProfile.unavailableReason(value,realm:realm)==nil else{throw AIAnalysisError.stale}
            let standardID = RealmGlobalState.GetInstanceWith(realm: realm)?.defaultSpeakerID
            return SpeakerAICandidate(value, realm: realm, standardID: standardID)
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
            operationFailure=NSLocalizedString("IrodoriL10n_Could_not_save_the_draft_The_latest_change_was_not_applied", value: "Could not save the draft. The latest change was not applied.", comment: "Irodori and AI interface")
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
        catch {resumeAvailable=true;operationFailure=NSLocalizedString("IrodoriL10n_Could_not_load_the_saved_review_The_file_was_kept_Discard_it_or_chec", value: "Could not load the saved review. The file was kept. Discard it or check device storage.", comment: "Irodori and AI interface")}
    }
    private func resumeReview() {
        guard let saved=savedReview else{return}
        if integratedDialogue {
            do {
                let fresh=try load(saved.snapshot.chapter)
                guard fresh.novelID==saved.snapshot.novelID,fresh.hash==saved.snapshot.hash,fresh.quotes==saved.snapshot.quotes else{throw AIAnalysisError.stale}
                onFinished?()
            }catch{operationFailure=NSLocalizedString("AIAnalysis_SavedInputsChanged",value:"The saved draft is still on this device but its inputs changed. Discard it explicitly if you want to request a new analysis.",comment:"")}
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
        } catch {applyBlocked=true;operationFailure=NSLocalizedString("IrodoriL10n_The_text_or_character_information_changed_so_applying_results_is_on", value: "The text or character information changed, so applying results is on hold. Results were not deleted.", comment: "Irodori and AI interface")}
    }
    private func discardReview() {
        do {try reviews.discard(novelID,savedReview?.snapshot.chapter ?? snapshot?.chapter ?? initialChapter,mode:mode);savedReview=nil;resumeAvailable=false;prepare(initialChapter);if discardAndExit || legacyReviewOnly{finishReview()}}
        catch {operationFailure=NSLocalizedString("IrodoriL10n_Could_not_discard_the_draft_Results_were_kept", value: "Could not discard the draft. Results were kept.", comment: "Irodori and AI interface")}
    }
    private func updateDraft(_ change:(inout AIDialogueReviewDraft)->Void) {
        do {try updateDraftThrowing(change)} catch {operationFailure=NSLocalizedString("IrodoriL10n_Could_not_save_the_draft_The_latest_change_was_not_applied", value: "Could not save the draft. The latest change was not applied.", comment: "Irodori and AI interface")}
    }
    private func updateDraftThrowing(_ change:(inout AIDialogueReviewDraft)throws->Void)throws {
        guard var saved=savedReview,saved.result.assignmentIDs.isEmpty else{throw AIAnalysisError.stale}
        var draft=reviewDraft;try change(&draft);saved.draft=draft
        try reviews.save(saved);savedReview=saved;reviewDraft=draft
    }
    private func prepare(_ chapter:Int) {
        applyBlocked=false;session.reset();reviewDraft = .init();correctingQuote=nil;merge=[:];applied=false;exitOnOK=false;message=nil;successNotice=nil
        do{snapshot=try load(chapter)}catch{snapshot=nil;operationFailure=AIChatGPTConnection.errorMessage(error)}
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
#endif

struct AIBatchRunSummary: Equatable {
    let peoplePages:Int,dialoguePages:Int,elapsed:TimeInterval
    var noAudioTarget=false
    var shouldWriteNotice:Bool {elapsed.isFinite && elapsed>600}
    func title(failed:Bool=false,localization:Bundle = .main)->String {
        if failed {
            return NSLocalizedString("AIBatch_ResultFailed",bundle:localization,value:"AI analysis stopped due to an error",comment:"AI run result")
        }
        return NSLocalizedString("AIBatch_ResultCompleted",bundle:localization,value:"AI analysis is complete",comment:"AI run result")
    }
    func detail(localization:Bundle = .main)->String {
        func localized(_ key:String,_ fallback:String)->String {
            NSLocalizedString("AIBatch_"+key,bundle:localization,value:fallback,comment:"AI run result")
        }
        let seconds=elapsed.isFinite ? Int(min(Double(Int32.max),max(0,elapsed))) : 0
        var lines=[
            localized("ResultUsedPages","Pages analyzed with AI"),
            String(format:localized("ConsentExtractPagesV2","Character extraction: %d page(s)"),peoplePages),
            String(format:localized("ConsentDialoguePagesV2","Speaker assignment: %d page(s)"),dialoguePages),
            "",
            String(format:localized("ResultElapsed","Elapsed time: %d min %02d sec"),seconds/60,seconds%60)
        ]
        if noAudioTarget {lines.append(localized("ResultNoAudioTarget","There were no dialogue assignments eligible for audio preparation."))}
        return lines.joined(separator:"\n")
    }
    func recordNoticeIfLong(failed:Bool) {
        guard shouldWriteNotice else{return}
        AppInformationLogger.AddLogWithStruct(message:title(failed:failed)+"\n\n"+detail(),isForDebug:false,category:"ai-batch-result")
    }
}

@MainActor final class AIBatchRunSession:ObservableObject {
    @Published private(set) var running=false
    @Published private(set) var busy=false
    @Published private(set) var progress=""
    private(set) var runID:UUID?
    private(set) var resultSummary:AIBatchRunSummary?
    private(set) var startedAtUptime:TimeInterval?
    @Published private(set) var recent=AIBatchProgressHistory()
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
        let began=ProcessInfo.processInfo.systemUptime
        startedAtUptime=began;recent = .init()
        runID=UUID();busy=true;running=true;progress="";resultSummary=nil
        if keepAwake {let owner="ai-batch-"+UUID().uuidString;self.owner=owner;idleTimer.set(true,owner:owner)}
        task=Task{@MainActor [self] in
            var people=0,dialogue=0
            func summarize()->AIBatchRunSummary {
                .init(peoplePages:people,dialoguePages:dialogue,elapsed:ProcessInfo.processInfo.systemUptime-began)
            }
            do {
                let value=try await AIBatchRunner.run(initial,load:load,rule:rule,client:client,context:context,failureLog:failureLog,phaseAlreadySaved:phaseAlreadySaved,didProcessPhase:{page,stage in
                    if stage == .people {people+=1}else{dialogue+=1}
                    recent.record(page:page,mode:stage,elapsed:ProcessInfo.processInfo.systemUptime-began)
                },checkpoint:{draft in
                    guard self.running,!Task.isCancelled else{throw CancellationError()};try checkpoint(draft)
                },progress:{page,mode in
                    guard self.running,!Task.isCancelled else{return}
                    let stage=mode == .people ? NSLocalizedString("AIBatch_People",value:"Character extraction",comment:"") : NSLocalizedString("AIBatch_Dialogue",value:"Speaker inference",comment:"")
                    self.progress=String(format:NSLocalizedString("AIBatch_Page",value:"Page %d",comment:""),page)+" — "+stage
                })
                if running,!Task.isCancelled {
                    resultSummary=summarize()
                    releaseAwake()
                    complete(value)
                }
            }catch{
                if running,!Task.isCancelled {
                    resultSummary=summarize()
                    releaseAwake()
                    failed(error)
                }
            }
            running=false;releaseAwake();task=nil;busy=false
            let release=deferredRelease;deferredRelease=nil;release?()
        }
        return true
    }
}

@MainActor struct AIBatchAnalysisView:View {
    private struct ActionNotice {
        let title:String,detail:String
    }

    // Only the active app process remembers choices for a new run. An
    // interrupted run still uses the settings stored on that run itself.
    private static var sessionSkipEarlierPeople=true
    private static var sessionPrepareAudio=false

    let novelID:String,initialChapter:Int,lastChapter:Int
    @ObservedObject var store:AIConnectionStore
    let chatGPT:AIChatGPTConnection,compatible:AICompatibleConnection
    let load:(Int)throws->AIAnalysisSnapshot,rule:()throws->String
    private var discardTitle:String { l("DiscardDirectWork","Discard unfinished work (keep applied results)") }
    var hasConfiguredRule=true
    var onConfigureRule:(()->Void)?=nil
    var onSuccessfulFinish:((AIBatchRunSummary?)->Void)?=nil
    var onPostAnalysisAudio:((Int?)->Void)?=nil
    var initialStatus=""
    var directlyResume=false
    var sharedOwner:UUID?=nil
    @State private var castAvailable:Bool?
    private var readyForChosenMode:Bool {hasConfiguredRule || (draft?.phases ?? phases) == .peopleOnly}
    private var consentMessage:String {
        let planSummary=previewPlan.map { Self.consentPlanSummary($0, localization:.main) } ?? ""
        let privacy=l("ConsentPrivacyV2","The AI receives relevant page text, dialogue information, and the character dictionary. Character extraction may also send approved voice and bundled icon information, but not images. Don’t send information you cannot share. Provider limits or charges may apply.")
        return planSummary + "\n\n" + privacy
    }
    static func consentPlanSummary(_ plan:AIBatchDraft.PhasePlan,localization:Bundle)->String {
        func line(_ key:String,_ english:String,_ count:Int)->String {
            String(format:NSLocalizedString("AIBatch_"+key,bundle:localization,value:english,comment:"Consecutive page AI consent summary"),count)
        }
        let extraction=Set(plan.remaining.filter{$0.mode == .people}.map(\.chapter)).count
        let dialogue=Set(plan.remaining.filter{$0.mode == .dialogue}.map(\.chapter)).count
        let savedPeople=Set(plan.saved.filter{$0.mode == .people}.map(\.chapter)).count
        let savedDialogue=Set(plan.saved.filter{$0.mode == .dialogue}.map(\.chapter)).count
        let noUnassigned=Set(plan.notNeeded.filter{$0.mode == .dialogue}.map(\.chapter)).count
        func heading(_ key:String,_ english:String)->String {
            NSLocalizedString("AIBatch_"+key,bundle:localization,value:english,comment:"Consecutive page AI consent heading")
        }
        var sending=[
            heading("ConsentSentPagesHeading","Pages to analyze with AI"),
            line("ConsentExtractPagesV2","Character extraction: %d page(s)",extraction),
            line("ConsentDialoguePagesV2","Speaker assignment: %d page(s)",dialogue)
        ]
        if noUnassigned>0 {
            sending.append("")
            sending.append(heading("ConsentNoDialogueHeading","Pages skipped (no dialogue to assign)"))
            sending.append(line("ConsentDialoguePagesV2","Speaker assignment: %d page(s)",noUnassigned))
        }
        if savedPeople>0 {
            sending.append("")
            sending.append(heading("ConsentCompletedPeopleHeading","Steps skipped (pages already analyzed for characters)"))
            sending.append(line("ConsentExtractPagesV2","Character extraction: %d page(s)",savedPeople))
        }
        if savedDialogue>0 {
            sending.append("")
            sending.append(heading("ConsentCompletedHeading","Steps skipped (already completed)"))
            sending.append(line("ConsentDialoguePagesV2","Speaker assignment: %d page(s)",savedDialogue))
        }
        return sending.joined(separator:"\n")
    }
    private var speakerOnlyBlocked:Bool {
        (draft?.phases ?? phases) == .dialogueOnly && draft?.complete != true && castAvailable == false
    }
    var beginDirect:((AIBatchDraft)throws->Void)?=nil
    var publishDirect:((AIBatchDraft)throws->Void)?=nil
    var windowScene:UIWindowScene?=nil
    var reviews=AIBatchReviewStore()
    @State private var first=1
    @State private var last=1
    @State private var firstText="1"
    @State private var lastText="1"
    private enum RangeField:Hashable {case first,last}
    @FocusState private var rangeField:RangeField?
    @State private var connection=""
    @State private var message=""
    @State private var failure:AIAnalysisFailure?
    @State private var returnedSuccess=false
    @State private var returnAfterSuccess=false
    @State private var draft:AIBatchDraft?
    @StateObject private var session=AIBatchRunSession()
    @State private var foreground=true
    @State private var presentedRun:UUID?
    @State private var storefrontAllowsAnalysis=StorefrontFeaturePolicy.allowsOptionalFeatures
    @State private var owner=UUID()
    private var leaseOwner:UUID {sharedOwner ?? owner}
    @State private var locked=false
    @State private var loadFailed=false
    @State private var confirmSend=false
    @State private var prepareAudioAfterAI=false
    @State private var sendAfterLongConsentDismisses=false
    @State private var extensionLast:Int?=nil
    @State private var previewPlan:AIBatchDraft.PhasePlan?=nil
    @State private var consentPreparation:Task<Void,Never>?
    @State private var actionNotice:ActionNotice?
    @State private var pendingRunFailure:ActionNotice?
    @State private var reviewedBatch:AIBatchDraft?=nil
    @State private var confirmDiscard=false
    @State private var phases:AIBatchPhases = .both
    @State private var skipEarlierPeopleExtraction=true
    @State private var completedPeoplePages:[Int]=[]
    @State private var completedPeopleRange:ClosedRange<Int>?
    private var selectedPeopleRange:ClosedRange<Int>? {
        if !(draft?.phases ?? phases).extractsPeople || movingRangeSlider {return nil}
        if let draft {return draft.first...(extensionLast ?? draft.last)}
        return checkedRange
    }
    static func compactPeoplePages(_ pages:[Int],localization:Bundle = .main)->String {
        var spans:[ClosedRange<Int>]=[]
        for page in Set(pages.filter{$0>0 && $0<Int.max}).sorted() {
            if let last=spans.last,last.upperBound+1==page {spans[spans.count-1]=last.lowerBound...page}
            else {spans.append(page...page)}
        }
        let gap=NSLocalizedString("AIBatch_CompletedPeopleRangeSeparator",bundle:localization,value:"–",comment:"AI extraction page range")
        let delimiter=NSLocalizedString("AIBatch_CompletedPeopleListSeparator",bundle:localization,value:", ",comment:"AI extraction page list")
        let displayed=spans.prefix(32).map { $0.lowerBound==$0.upperBound ? String($0.lowerBound) : String($0.lowerBound)+gap+String($0.upperBound) }
        return displayed.joined(separator:delimiter)+(displayed.count<spans.count ? " …":"")
    }
    private func refreshPeopleCompletionList() async {
        guard let range=selectedPeopleRange else {completedPeopleRange=nil;completedPeoplePages=[];return}
        do {
            try await Task.sleep(nanoseconds:200_000_000)
            let configuration=try RealmUtil.GetRealm().configuration,activeRule=try rule(),id=novelID
            let worker=Task.detached(priority:.utility) {
                try autoreleasepool {
                    let realm=try Realm(configuration:configuration)
                    return try AIAnalysisRealmStore.completedPeoplePages(realm:realm,novelID:id,range:range,rule:activeRule)
                }
            }
            let pages=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
            try Task.checkCancellation()
            guard selectedPeopleRange==range,try rule()==activeRule else{return}
            completedPeoplePages=pages;completedPeopleRange=range
        } catch {
            if !Task.isCancelled,selectedPeopleRange==range {completedPeoplePages=[];completedPeopleRange=nil}
        }
    }

    @State private var consentIdentity=""
    @State private var movingRangeSlider=false
    private var row:AIConnectionRecord?{store.records.first{$0.id.uuidString==connection}}
    private func l(_ key:String,_ english:String)->String{NSLocalizedString("AIBatch_"+key,value:english,comment:"Consecutive page AI analysis")}
    private var availableChapters:ClosedRange<Int> {1...max(1,lastChapter)}
    private var enteredFirst:Int? {AIBatchDraft.chapterNumber(firstText,in:availableChapters)}
    private var enteredLast:Int? {AIBatchDraft.chapterNumber(lastText,in:availableChapters)}
    private var checkedRange:ClosedRange<Int>? {
        guard let start=enteredFirst,let end=enteredLast,start<=end else{return nil}
        return start...end
    }
    private var maximumRangeSelected:Bool {enteredLast==lastChapter && (enteredFirst ?? first)<lastChapter}
    private func setRange(_ start:Int,_ end:Int) {
        first=start;last=end;firstText=String(start);lastText=String(end)
    }
    private func finishRangeEntry() {
        if rangeField == .first,let start=enteredFirst,let end=enteredLast {setRange(start,max(start,end))}
        else if let range=checkedRange {setRange(range.lowerBound,range.upperBound)}
        rangeField=nil
    }
    private func rangeSlider(firstControl:Bool)->some View {
        let start=enteredFirst ?? first
        let domain = firstControl || start==availableChapters.upperBound
            ? availableChapters : start...availableChapters.upperBound
        let value = firstControl ? start : max(start,enteredLast ?? last)
        let label=firstControl ? l("FirstInput","First page") : l("LastInput","Last page")
        let binding=Binding<Double>(get:{Double(value)},set:{ value in
            let page=Int(value.rounded())
            let start=enteredFirst ?? first
            if firstControl {
                setRange(page,max(page,enteredLast ?? last))
            }else{
                setRange(start,max(start,page))
            }
        })
        return Slider(value:binding,in:Double(domain.lowerBound)...Double(domain.upperBound),step:1,onEditingChanged:{ editing in
            movingRangeSlider=editing
            if editing {rangeField=nil}
            else {refreshAvailability()}
        })
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(String(value)))
        .accessibilityIdentifier(firstControl ? "AIBatchFirstSlider" : "AIBatchLastSlider")
        .disabled(busy || !firstControl && start==availableChapters.upperBound)
    }
    private var longRangeNotice:String? {
        guard AIBatchDraft.requiresLongRangeWarning(first:draft?.first ?? first,last:extensionLast ?? draft?.last ?? last) else{return nil}
        return l("LongRangeWarning","This range exceeds 10 pages. Because AI analyzes one page at a time, an early mistake may affect later pages. This can use a substantial amount of your AI allowance.")
    }
    private func consentPresentation(warning:Bool)->Binding<Bool> {
        Binding(get:{confirmSend && (longRangeNotice != nil)==warning},
                set:{if !$0,(longRangeNotice != nil)==warning {confirmSend=false}})
    }
    private func finishLongConsent() {
        guard sendAfterLongConsentDismisses else{return}
        sendAfterLongConsentDismisses=false
        start()
    }
    private var running:Bool{session.running}
    private var busy:Bool{session.busy || presentedRun != nil || consentPreparation != nil}
    // The app is UIKit-hosted; SwiftUI's scenePhase can remain inactive in
    // this hosting controller. Observe its actual window scene instead.
    private var actuallyForeground:Bool {UIApplication.shared.applicationState == .active && (windowScene.map{$0.activationState == .foregroundActive} ?? true)}
    var body:some View {
        Group {
            if storefrontAllowsAnalysis { analysisList }
            else { List { Text(l("StorefrontUnavailable","AI analysis is not available in this App Store region. Saved results are kept.")) } }
        }
        .onReceive(NotificationCenter.default.publisher(for:StorefrontFeaturePolicy.changed)){_ in
            storefrontAllowsAnalysis=StorefrontFeaturePolicy.allowsOptionalFeatures
            if !storefrontAllowsAnalysis {cancelConsentPreparation();confirmSend=false;sendAfterLongConsentDismisses=false;stop()}
        }
    }
    private var analysisList:some View {
        List {
            Section {
                Text(l("Introduction","The selected AI reads the novel text to find characters or infer who is speaking. Results are added only for new characters and unassigned dialogue. Existing characters and assignments are kept. Requests may fail, take time, use your allowance, or incur charges.")).font(.footnote)
                if let draft {Text("\(draft.first)–\(draft.last)");Text(String(format:l("Progress","Completed pages: %d / %d"),draft.completedPages,draft.last-draft.first+1)).accessibilityIdentifier("AIBatchProgress")
                    Text(draft.phases.title)
                    if !draft.complete {let page=draft.pages.first(where:{!draft.isComplete($0)});let stage=draft.nextStage == .people ? l("People","Character extraction"):l("Dialogue","Speaker inference");Text(String(format:l("NextStage","Next: page %d — %@"),draft.nextPage,stage));if let state=page?.stage{Text(String(format:l("SavedChunks","Saved request results: %d"),state.completed));if state.responseUnknown{Text(l("ResponseUnknown","The previous request may have been submitted, but its response was not saved. Explicit resume may send that request again.")).font(.footnote)}}}
                }
                if let draft,!busy,draft.last<lastChapter {
                    Stepper(String(format:l("Last","Last page: %d"),extensionLast ?? draft.last),value:Binding(get:{extensionLast ?? draft.last},set:{extensionLast=$0}),in:draft.last...lastChapter)
                        .accessibilityIdentifier("AIBatchExtendLast")
                }
                if !hasConfiguredRule {
                    Text(l("RuleRequired","Set up dialogue detection before assigning speakers. You can still extract characters. Saved reviews are kept.")).font(.footnote)
                    if let onConfigureRule {Button(l("ConfigureRule","Configure dialogue detection…"),action:onConfigureRule)}
                }
                if speakerOnlyBlocked {Text(AIAnalysisError.dialogueOnlyNoCharacters.localizedDescription).font(.footnote).accessibilityIdentifier("AIBatchNoCast")}
                if draft==nil {
                    Group {
                    Picker(l("Phases","Analyze"),selection:$phases){ForEach(AIBatchPhases.allCases.filter{$0 != .dialogueOnly || castAvailable != false},id:\.self){Text($0.title).tag($0)}}.accessibilityIdentifier("AIBatchPhases")
                    if castAvailable == false,phases != .dialogueOnly {Text(AIAnalysisError.dialogueOnlyNoCharacters.localizedDescription).font(.footnote).accessibilityIdentifier("AIBatchNoCast")}
                    HStack {
                        Text(l("FirstInput","First page"))
                        TextField(l("FirstInput","First page"),text:$firstText).keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing).focused($rangeField,equals:.first)
                            .onSubmit{finishRangeEntry()}.accessibilityIdentifier("AIBatchFirstInput")
                        Stepper(onIncrement:{
                            if let page=enteredFirst,page<availableChapters.upperBound {setRange(page+1,max(page+1,enteredLast ?? last))}
                        },onDecrement:{
                            if let page=enteredFirst,page>1 {setRange(page-1,max(page-1,enteredLast ?? last))}
                        }) {Text(l("FirstInput","First page"))}.labelsHidden().accessibilityIdentifier("AIBatchFirstPage")
                    }
                    if availableChapters.upperBound>1 {rangeSlider(firstControl:true)}
                    HStack {
                        Text(l("LastInput","Last page"))
                        TextField(l("LastInput","Last page"),text:$lastText).keyboardType(.numberPad)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing).focused($rangeField,equals:.last)
                            .onSubmit{finishRangeEntry()}.accessibilityIdentifier("AIBatchLastInput")
                        Stepper(onIncrement:{
                            if let page=enteredLast,let start=enteredFirst,page<availableChapters.upperBound {setRange(start,max(start,page+1))}
                        },onDecrement:{
                            if let page=enteredLast,let start=enteredFirst,page>start {setRange(start,page-1)}
                        }) {Text(l("LastInput","Last page"))}.labelsHidden().accessibilityIdentifier("AIBatchLastPage")
                    }
                    if availableChapters.upperBound>1 {rangeSlider(firstControl:false)}
                    if checkedRange==nil {
                        Text(String(format:l("InvalidRangeInput","Enter a first and last page between 1 and %d. The last page must not precede the first."),availableChapters.upperBound)).font(.footnote).accessibilityIdentifier("AIBatchInvalidRange")
                    }
                    Button(maximumRangeSelected ? l("MinimumRange","Use minimum range (1 page)") : String(format:l("MaximumRange","Use maximum range (%d pages)"),max(1,lastChapter-(enteredFirst ?? first)+1))){
                        guard let start=enteredFirst else{return}
                        setRange(start,maximumRangeSelected ? start:max(start,lastChapter));rangeField=nil
                    }.disabled(enteredFirst.map{lastChapter<=$0} ?? true).accessibilityIdentifier("AIBatchMaximumRange")
                    }.disabled(consentPreparation != nil)
                }
                if (draft?.phases ?? phases).infersSpeakers {
                    Toggle(l("PrepareAudio","Prepare audio after AI analysis"),isOn:Binding(
                        get:{prepareAudioAfterAI},
                        set:{prepareAudioAfterAI=$0;Self.sessionPrepareAudio=$0}
                    ))
                        .disabled(busy).accessibilityIdentifier("AIBatchPrepareAudio")
                }
                if (draft?.phases ?? phases).extractsPeople {
                    Toggle(l("SkipEarlierPeopleExtraction","Skip pages where characters were already extracted"),isOn:Binding(
                        get:{draft?.skipsEarlierPeople ?? skipEarlierPeopleExtraction},
                        set:{skipEarlierPeopleExtraction=$0;Self.sessionSkipEarlierPeople=$0}
                    )).disabled(draft != nil || busy).accessibilityIdentifier("AIBatchSkipEarlierPeople")
                    if completedPeopleRange==selectedPeopleRange,!completedPeoplePages.isEmpty {
                        Text(String(format:l("CompletedPeopleRange","Characters already extracted: %@"),Self.compactPeoplePages(completedPeoplePages)))
                            .font(.footnote).accessibilityIdentifier("AIBatchCompletedPeopleRange")
                    }
                }
                Picker(l("Connection","AI to use"),selection:$connection){Text(l("None","Not selected")).tag("");ForEach(store.records){Text($0.name).tag($0.id.uuidString)}}.disabled(draft != nil || busy)
                TabSafeNavigationLink(l("Settings","AI connection settings")){AIConnectionSettingsView(store:store,connection:chatGPT,compatible:compatible)}.disabled(busy).accessibilityIdentifier("AIBatchConnectionSettings")
                if session.busy && !running {Text(l("Stopping","Waiting for the current request to stop…")).font(.footnote)}
                if consentPreparation != nil {
                    ProgressView(l("PreparingConsent","Checking selected pages…")).accessibilityIdentifier("AIBatchPreparingConsent")
                    Button(l("Cancel","Cancel")){cancelConsentPreparation()}.accessibilityIdentifier("AIBatchCancelPreparation")
                } else if !running && !loadFailed && (draft?.complete != true || (extensionLast ?? 0) > (draft?.last ?? Int.max)) {
                    Button(draft == nil ? l("Start","Start analysis…") : l("Resume","Resume analysis…")){prepareConsent()}.disabled(!locked || busy || !foreground || row?.modelID.isEmpty != false || !readyForChosenMode || speakerOnlyBlocked || (draft==nil && checkedRange==nil)).buttonStyle(.borderedProminent).accessibilityIdentifier("AIBatchStart")
                }
                if !message.isEmpty{Text(message).font(.footnote)}
                if let failure, failure.logID != nil {
                    TabSafeNavigationLink(l("FailureLog","Open this request’s diagnostic log")) {
                        AIAnalysisFailureLogView(failure:failure)
                    }.accessibilityIdentifier("AIBatchFailureDiagnostics")
                }
            }
            if (draft != nil || loadFailed) && !running {
                Button(discardTitle,role:.destructive){confirmDiscard=true}.disabled(!locked || busy)
            }
        }.aiDismissKeyboardOnScroll().navigationTitle(l("Title","Analyze consecutive pages…"))
            .toolbar {
                ToolbarItemGroup(placement:.keyboard) {
                    if rangeField != nil {Spacer();Button(l("RangeInputDone","Done")){finishRangeEntry()}}
                }
            }
            .task(id:selectedPeopleRange) {await refreshPeopleCompletionList()}
            .onChange(of:first){_ in if !movingRangeSlider{refreshAvailability()}}
            .onChange(of:last){_ in if !movingRangeSlider{refreshAvailability()}}
            .onChange(of:session.busy){_ in finishSuccessfulReturnIfReady()}
            .onAppear{foreground=actuallyForeground;session.returned();open();refreshAvailability()}.onDisappear{cancelConsentPreparation();stop();presentedRun=nil;if locked,sharedOwner==nil{let store=reviews,id=novelID,lease=leaseOwner;session.leave{store.release(id,owner:lease)};locked=false}}
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)){_ in foreground=false;cancelConsentPreparation();stop()}
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)){_ in foreground=actuallyForeground}
            .onReceive(NotificationCenter.default.publisher(for:UIScene.willDeactivateNotification)){note in if let windowScene,(note.object as? UIScene) === windowScene{foreground=false;cancelConsentPreparation();stop()}}
            .onReceive(NotificationCenter.default.publisher(for:UIScene.didActivateNotification)){note in if let windowScene,(note.object as? UIScene) === windowScene{foreground=actuallyForeground}}
            .sheet(isPresented:Binding(get:{running},set:{if !$0,let shown=presentedRun,shown==session.runID{stop()}}),onDismiss:{let shown=presentedRun;presentedRun=nil;if let shown,shown==session.runID,running{stop()};finishSuccessfulReturnIfReady();if let pendingRunFailure { actionNotice=pendingRunFailure;self.pendingRunFailure=nil }}){
                AIAnalysisProgressModal(progress:session.progress,notice:l("KeepOpen","Keep this screen open. Going to the background interrupts analysis. Completed results are saved and you can resume from where you stopped."),cancelLabel:l("Stop","Stop"),startedAtUptime:session.startedAtUptime,recent:session.recent,cancel:{stop()})
                    .onAppear{presentedRun=session.runID}
            }
            .sheet(isPresented:consentPresentation(warning:true),onDismiss:finishLongConsent){
                if let warning=longRangeNotice {
                    AIBatchLongConsentView(title:l("ConsentTitleV2","Start AI analysis?"),
                        warningTitle:l("LongRangeWarningHeading","Warning"),warning:warning,
                        message:consentMessage,cancelTitle:l("Cancel","Cancel"),
                        sendTitle:l("SendAction","Send and analyze"),
                        cancel:{confirmSend=false},send:{
                            sendAfterLongConsentDismisses=true
                            confirmSend=false
                        })
                }
            }
            .alert(actionNotice?.title ?? l("ConsentTitleV2","Start AI analysis?"),isPresented:Binding(
                get:{actionNotice != nil || consentPresentation(warning:false).wrappedValue},
                set:{if !$0 {
                    if actionNotice != nil {actionNotice=nil}
                    else {consentPresentation(warning:false).wrappedValue=false}
                }}
            )) {
                if actionNotice != nil {
                    Button(NSLocalizedString("OK_button",comment:"OK"),role:.cancel){actionNotice=nil}
                } else {
                    Button(l("Cancel","Cancel"),role:.cancel){}
                    Button(l("SendAction","Send and analyze")){start()}
                }
            } message:{Text(actionNotice?.detail ?? consentMessage)}
            .alert(discardTitle,isPresented:$confirmDiscard){Button(l("Cancel","Cancel"),role:.cancel){};Button(l("Confirm","Confirm"),role:.destructive){do{try reviews.discard(novelID);draft=nil;useSessionOptions();loadFailed=false;message="";failure=nil}catch{actionNotice=ActionNotice(title:l("CannotStart","Could not start AI analysis"),detail:error.localizedDescription)}}}
    }
    private func useSessionOptions() {
        skipEarlierPeopleExtraction=Self.sessionSkipEarlierPeople
        prepareAudioAfterAI=Self.sessionPrepareAudio
    }
    private func open(){
        guard !locked else{return};locked=reviews.acquire(novelID,owner:leaseOwner)
        if message.isEmpty{message=initialStatus}
        guard locked else{message=l("Busy","This novel is already open in another batch analysis screen.");return}
        let initial=min(max(1,initialChapter),max(1,lastChapter));setRange(initial,initial)
        do {
            draft=try reviews.loadActive(novelID)
            loadFailed=false
            if let saved=draft {
                guard let publishDirect else{throw AIAnalysisError.stale}
                if saved.hasCompletedDirectPhase {try publishDirect(saved)}
                if saved.complete {try completeSavedWork();return}
            }
            if let draft {
                connection=draft.connectionID;phases=draft.phases
                prepareAudioAfterAI=draft.prepareAudioAfterAI==true
                if directlyResume,!draft.complete {prepareConsent()}
            } else {
                useSessionOptions()
                if connection.isEmpty {
                    let previous=UserDefaults.standard.string(forKey:"AIAnalysis.lastConnection.v1") ?? ""
                    connection=store.records.contains{$0.id.uuidString==previous} ? previous : store.records.first?.id.uuidString ?? ""
                }
            }
        } catch {loadFailed=true;actionNotice=ActionNotice(title:l("CannotStart","Could not start AI analysis"),detail:error.localizedDescription)}
    }
    @State private var finishedSummary:AIBatchRunSummary?
    private func completeSavedWork(summary:AIBatchRunSummary?=nil)throws {
        try reviews.discard(novelID)
        finishedSummary=summary
        draft=nil;failure=nil
        message=l("DirectDone","AI results have been applied.")
        returnAfterSuccess=true
        finishSuccessfulReturnIfReady()
    }
    private func finishSuccessfulReturnIfReady() {
        // UIKit cannot safely pop the hosting controller while the progress modal
        // is still dismissing. Very fast runs may never present the sheet.
        guard returnAfterSuccess,!returnedSuccess,!session.busy,presentedRun==nil else{return}
        returnedSuccess=true
        Task { @MainActor in
            await Task.yield()
            onSuccessfulFinish?(finishedSummary)
        }
    }
    private func refreshAvailability() {
        let saved=try? reviews.loadActive(novelID)
        if let saved {
            castAvailable = !saved.inferenceDictionary.isEmpty
        }else{
            castAvailable=(try? load(first).people.isEmpty).map{ !$0 }
        }
        if saved==nil,castAvailable==false,phases == .dialogueOnly {phases = .both}
    }
    private func stop(){guard running else{return};session.stop();message=l("Stopped","Stopped. Saved results are kept; resume explicitly to continue.")}
    private func cancelConsentPreparation() {
        consentPreparation?.cancel()
        consentPreparation=nil
    }
    private func showActionFailure(_ error:Error) {
        actionNotice=ActionNotice(title:l("CannotStart","Could not start AI analysis"),detail:error.localizedDescription)
    }
    private func prepareConsent() {
        guard StorefrontFeaturePolicy.allowsOptionalFeatures,!busy,readyForChosenMode else{return}
        if draft==nil {
            guard let range=checkedRange else{return}
            setRange(range.lowerBound,range.upperBound);rangeField=nil
        }
        consentIdentity=row?.analysisIdentity ?? "";reviewedBatch=nil;previewPlan=nil
        do{
            guard let row else{throw AIAnalysisError.noConnection}
            let activeRule=try rule()
            let value:AIBatchDraft
            if let draft {
                guard draft.identityHash==AIAnalysisSnapshot.digest(row.analysisIdentity),draft.connectionID==row.id.uuidString else{throw AIAnalysisError.stale}
                value=try draft.extending(to:extensionLast ?? draft.last)
            }else{
                var new=try AIBatchDraft.begin(first:first,last:last,source:load(first),rule:activeRule,connectionID:row.id.uuidString,identity:row.analysisIdentity,phases:phases)
                new.directRunID=UUID().uuidString
                new.skipEarlierPeopleExtraction=skipEarlierPeopleExtraction
                value=new
            }
            try value.validateSpeakerOnlyCast()
            try checkPhasePlan(for:value,rule:activeRule) { plan in
                previewPlan=plan;reviewedBatch=value
                if plan.remaining.isEmpty {
                    actionNotice=ActionNotice(title:l("ConsentNothingV2","There’s nothing to send for these pages."),
                        detail:Self.consentPlanSummary(plan,localization:.main))
                } else {
                    confirmSend=true
                }
            }
        }catch{showActionFailure(error)}
    }
    private func checkPhasePlan(for value:AIBatchDraft, rule activeRule:String,
                                complete:@escaping(AIBatchDraft.PhasePlan)throws->Void)throws {
        // Open a Realm from the same configuration on the worker. Never
        // pass a live Realm or UIKit-owned loader to another thread.
        let configuration=try RealmUtil.GetRealm().configuration
        let work=Task.detached(priority:.userInitiated) {
            try autoreleasepool {
                try Task.checkCancellation()
                let realm=try Realm(configuration:configuration)
                return try AIAnalysisRealmStore.consentPhasePlan(realm:realm,draft:value,rule:activeRule)
            }
        }
        consentPreparation=Task { @MainActor in
            do{
                let plan=try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
                try Task.checkCancellation()
                consentPreparation=nil
                guard actuallyForeground,row?.analysisIdentity==consentIdentity else{return}
                guard try rule()==activeRule else{throw AIAnalysisError.stale}
                try complete(plan)
            } catch is CancellationError {
                if !Task.isCancelled {consentPreparation=nil}
            } catch {
                if !Task.isCancelled {consentPreparation=nil;showActionFailure(error)}
            }
        }
    }
    private func start(){
        guard StorefrontFeaturePolicy.allowsOptionalFeatures,locked,!busy,foreground,actuallyForeground,readyForChosenMode,let row,row.analysisIdentity==consentIdentity else{return}
        failure=nil
        do {
            let activeRule=try rule()
            let initial:AIBatchDraft
            if draft != nil {
                guard let saved=try reviews.loadActive(novelID),
                      saved.identityHash==AIAnalysisSnapshot.digest(row.analysisIdentity),saved.connectionID==row.id.uuidString else{throw AIAnalysisError.stale}
                initial=try saved.extending(to:extensionLast ?? saved.last)
            } else {
                var value=try AIBatchDraft.begin(first:first,last:last,source:load(first),rule:activeRule,connectionID:row.id.uuidString,identity:row.analysisIdentity,phases:phases)
                value.directRunID=reviewedBatch?.directRunID
                value.skipEarlierPeopleExtraction=reviewedBatch?.skipEarlierPeopleExtraction
                guard value.directRunID != nil else{throw AIAnalysisError.stale}
                initial=value
            }
            try initial.validateSpeakerOnlyCast()
            guard let reviewedBatch,initial.pages==reviewedBatch.pages,initial.last==reviewedBatch.last,
                  initial.directRunID==reviewedBatch.directRunID else{throw AIAnalysisError.stale}
            try checkPhasePlan(for:initial,rule:activeRule) { plan in
                guard plan==previewPlan else{throw AIAnalysisError.stale}
                try startApproved(initial,connection:row)
            }
        }catch{showActionFailure(error)}
    }
    private func startApproved(_ approved:AIBatchDraft,connection row:AIConnectionRecord)throws {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        var initial=approved
        initial.prepareAudioAfterAI=prepareAudioAfterAI && initial.phases.infersSpeakers ? true : nil
        try reviews.save(initial);draft=initial;extensionLast=nil
        if initial.directRunID != nil,!initial.hasCompletedDirectPhase {
            guard let beginDirect else{throw AIAnalysisError.stale}
            try beginDirect(initial)
        }
        if initial.directRunID != nil,initial.hasCompletedDirectPhase {
            guard let publishDirect else{throw AIAnalysisError.stale}
            try publishDirect(initial)
        }
        var appliedFrontier=initial.directRunID != nil ? initial.latestDirectPhase:nil
        let client=try AIConfiguredAnalysisClient(store:store,id:row.id,chatGPT:chatGPT,compatible:compatible)
        message=""
        let earlierPeoplePages=previewPlan?.earlierPeoplePages ?? []
        let ruleIdentity=initial.ruleIdentity
        session.start(initial,load:load,rule:rule,client:client,context:row.effectiveCapacity().context,phaseAlreadySaved:{source,mode in
            guard mode == .people,earlierPeoplePages.contains(source.chapter) else{return false}
            let realm=try RealmUtil.GetRealm()
            guard ManualDialoguePeopleCompletion.matches(realm,novelID:source.novelID,chapter:source.chapter,hash:source.hash,rule:ruleIdentity)
            else{throw AIAnalysisError.stale}
            return true
        },checkpoint:{value in
            try StorefrontFeaturePolicy.requireOptionalFeatures()
            try reviews.save(value);draft=value
            if value.directRunID != nil,let frontier=value.latestDirectPhase,frontier != appliedFrontier {
                guard let publishDirect else{throw AIAnalysisError.stale}
                try publishDirect(value);appliedFrontier=frontier
            }
        },complete:{value in
            do {
                let wantsAudio=value.prepareAudioAfterAI==true && value.phases.infersSpeakers
                let through=value.postAnalysisAudioEndChapter
                var summary=session.resultSummary
                summary?.noAudioTarget=wantsAudio && through==nil
                try completeSavedWork(summary:summary)
                if wantsAudio,let through {onPostAnalysisAudio?(through)}
                summary?.recordNoticeIfLong(failed:false)
            } catch {
                session.resultSummary?.recordNoticeIfLong(failed:true)
                pendingRunFailure=ActionNotice(title:NSLocalizedString("OperationError_Title",comment:""),detail:error.localizedDescription)
            }
        },failed:{error in
            session.resultSummary?.recordNoticeIfLong(failed:true)
            failure=AIAnalysisFailure.make(error,mode:draft?.nextStage ?? initial.nextStage,connectionID:row.id.uuidString)
            message=session.progress+"\n"+AIChatGPTConnection.errorMessage(error)
            if let reset=(error as? AIAnalysisFailureContext)?.resetDate{message += "\n"+NSLocalizedString("IrodoriL10n_Estimated_availability",value:"Estimated availability: ",comment:"")+reset.formatted(date:.abbreviated,time:.shortened)}
            if let failure { pendingRunFailure=ActionNotice(title:failure.title,detail:message) }
            if let saved=try? reviews.loadActive(novelID){draft=saved}
        })
    }

}

@MainActor private struct AIBatchLongConsentView: View {
    let title:String,warningTitle:String,warning:String,message:String,cancelTitle:String,sendTitle:String
    let cancel:()->Void,send:()->Void
    var body:some View {
        VStack(spacing:0) {
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    Text(title).font(.title2).bold().accessibilityAddTraits(.isHeader)
                    VStack(alignment:.leading,spacing:8) {
                        Label(warningTitle,systemImage:"exclamationmark.triangle.fill")
                            .font(.headline).foregroundStyle(.red)
                            .accessibilityAddTraits(.isHeader)
                        Text(warning).font(.body.weight(.semibold))
                            .accessibilityIdentifier("AIBatchLongWarning")
                    }
                    .padding(12)
                    .frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.red.opacity(0.10),in:RoundedRectangle(cornerRadius:12))
                    Text(message).font(.body).accessibilityIdentifier("AIBatchLongConsentDetails")
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding()
            }
            .accessibilityIdentifier("AIBatchLongConsentScroll")
            Divider()
            VStack(spacing:6) {
                Button(action:send) {Text(sendTitle).multilineTextAlignment(.center).frame(maxWidth:.infinity)}
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("AIBatchLongConsentSend")
                Button(role:.cancel,action:cancel) {Text(cancelTitle).multilineTextAlignment(.center).frame(maxWidth:.infinity,minHeight:44)}
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("AIBatchLongConsentCancel")
            }
            .padding(.horizontal)
            .padding(.vertical,8)
            .background(.regularMaterial)
        }
        .aiShowSheetDragIndicator()
        .accessibilityAction(.escape,cancel)
    }
}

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
@MainActor enum AIAnalysisUIFixture {
    final class HTTP:AIConnectionHTTP {
        private var batchFailureSent=false
        func send(_ request:URLRequest)async throws->(Data,Int) {
            if request.url!.path.hasSuffix("/api/v1/models"){
                if ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingCapacity"){return(try JSONSerialization.data(withJSONObject:["models":[["key":"fixture-model","type":"llm","max_context_length":262144,"loaded_instances":[["id":"fixture-model","config":["context_length":32768]]]]]]),200)}
                return(Data(),404)
            }
            if ProcessInfo.processInfo.arguments.contains("-ManualDialogueBatchFast"){await Task.yield()}
            else{try await Task.sleep(nanoseconds:ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingModalHold") ? 30_000_000_000 : ProcessInfo.processInfo.arguments.contains("-AIAnalysisTestingSlow") ? 8_000_000_000 : 1_500_000_000)}
            if request.url!.path.hasSuffix("/models"){return(try JSONSerialization.data(withJSONObject:["data":[["id":"fixture-model"]]]),200)}
            let flags=ProcessInfo.processInfo.arguments
            if flags.contains("-ManualDialogueBatchFailOnce"),!batchFailureSent {
                batchFailureSent=true
                return (try JSONSerialization.data(withJSONObject:["model":"fixture-model","choices":[["finish_reason":"stop","message":["content":"BATCH_REQUEST_EXPECTED_DIAGNOSTIC"]]]]),200)
            }
            if flags.contains("-AIAnalysisTestingFailureQuota"){throw AIAnalysisFailureContext(underlying:AIAnalysisError.quota,resetDate:flags.contains("-AIAnalysisTestingResetDate") ? Date(timeIntervalSince1970:2_000_000_000) : nil)}
            if flags.contains("-AIAnalysisTestingFailureSafety"){throw AIPCCError.guardrailViolation}
            let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            let messages=body["messages"] as! [[String:String]],input=try JSONSerialization.jsonObject(with:Data(messages.last!["content"]!.utf8)) as! [String:Any]
            var result:[String:Any]
            if let targets=input["targets"] as? [[String:Any]] {
                var rows = targets.map { ["quote_id": $0["quote_id"] as! String, "person_id": flags.contains("-AIAnalysisTestingUnknown") ? "UNKNOWN" : "p-a"] }
                if flags.contains("-ManualDialogueAICompletion"), !flags.contains("-ManualDialogueBatchFixture"), let last = rows.last {
                    rows.append(["quote_id": last["quote_id"]!, "person_id": "p-b"])
                }
                result = ["assignments": rows]
            }
            else if flags.contains("-ManualDialogueAliasSuggestionFixture"){
                result=["people":[],"alias_suggestions":[["person_id":"p-a","name":"エーさん","evidence":"Synthetic Aはエーさんと呼ばれていた。"]]]
            }
            else if flags.contains("-ManualDialogueBatchFixture") {let evidence="次郎が登場";result=["people":(input["page_text"] as? String ?? "").contains(evidence) ? [["candidate_id":"p0","name":"次郎","evidence":evidence]] : []]}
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


@MainActor struct AIResponseLogView:View {
    let connectionID:String?
    @State private var records:[AIResponseLog]=[]
    @State private var message:String?
    @State private var operationFailure:String?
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
        .operationErrorAlert($operationFailure)
        .alert(NSLocalizedString("IrodoriL10n_Delete_logs", value: "Delete logs?", comment: "Irodori and AI interface"),isPresented:$confirmClear){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Delete", value: "Delete", comment: "Irodori and AI interface"),role:.destructive){do{if let connectionID {try AIResponseLogStore.shared.clear(connectionID:connectionID)} else {try AIResponseLogStore.shared.clear()};reload()}catch{operationFailure=NSLocalizedString("IrodoriL10n_Could_not_delete_logs", value: "Could not delete logs.", comment: "Irodori and AI interface")}}}
    }
    private func reload(){do{records=try AIResponseLogStore.shared.load().filter{connectionID == nil || $0.connectionID==connectionID};message=records.isEmpty ? NSLocalizedString("IrodoriL10n_No_saved_failure_logs", value: "No saved diagnostic logs.", comment: "Irodori and AI interface") : nil}catch{operationFailure=NSLocalizedString("IrodoriL10n_Could_not_load_logs_The_original_file_has_not_been_changed", value: "Could not load logs. The original file has not been changed.", comment: "Irodori and AI interface")}}
}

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
