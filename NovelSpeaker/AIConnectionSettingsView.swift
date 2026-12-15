import SwiftUI
#if canImport(FoundationModels) && compiler(>=6.4)
import FoundationModels
#endif

enum AIPCCRegistrationEligibility {
    enum DeviceState {case eligible,notEligible,temporarilyUnavailable,unknown}
    static func shouldOffer(osSupported:Bool,device:DeviceState)->Bool {osSupported && device != .notEligible}
    static var current:Bool {
        #if canImport(FoundationModels) && compiler(>=6.4)
        if #available(iOS 27,macOS 27,*) {
            // Local on-device capability state only. Never construct/probe the PCC model.
            switch SystemLanguageModel.default.availability {
            case .unavailable(.deviceNotEligible):return shouldOffer(osSupported:true,device:.notEligible)
            case .unavailable(.appleIntelligenceNotEnabled),.unavailable(.modelNotReady):return shouldOffer(osSupported:true,device:.temporarilyUnavailable)
            case .available:return shouldOffer(osSupported:true,device:.eligible)
            @unknown default:return shouldOffer(osSupported:true,device:.unknown)
            }
        }
        #endif
        return false
    }
}

@MainActor final class AIConnectionEnvironment {
    static let shared=AIConnectionEnvironment()
    let store:AIConnectionStore
    let connection:AIChatGPTConnection
    let compatible:AICompatibleConnection
    private init() {
        store=AIConnectionStore.local()
        connection=AIChatGPTConnection(store:store,http:AIURLSessionHTTP(),browser:AIChatGPTBrowser())
        compatible=AICompatibleConnection(store:store,http:AIURLSessionHTTP())
    }
}

extension View {
    func operationErrorAlert(_ message: Binding<String?>, title: LocalizedStringKey = "OperationError_Title") -> some View {
        alert(title, isPresented: Binding(get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }), presenting: message.wrappedValue) { _ in
            Button("OK_button", role: .cancel) { message.wrappedValue = nil }
        } message: { Text($0) }
    }
}

/// The switch belongs to the normalized URL that was visible when enabled.
struct AICompatibleHTTPKeyOption: View {
    let urlText:String
    @Binding var consentURL:String?
    @State private var pendingURL:String?
    var body:some View {
        if let target=AICompatibleEndpoint.localHTTPKeyConsentTarget(urlText) {
            Button {
                if consentURL==target {consentURL=nil}
                else {pendingURL=target}
            } label: {
                Label(consentURL==target ? "AICompatible_RevokeHTTPKey" : "AICompatible_AllowHTTPKey",
                      systemImage:consentURL==target ? "checkmark.shield" : "exclamationmark.shield")
            }.accessibilityIdentifier("AICompatibleAllowHTTPKey")
            .alert("AICompatible_AllowHTTPKey",isPresented:Binding(get:{pendingURL != nil},set:{if !$0 {pendingURL=nil}}),presenting:pendingURL) { proposed in
                Button("Cancel_button",role:.cancel) {pendingURL=nil}
                Button("AICompatible_ConfirmHTTPKey") {
                    if proposed==AICompatibleEndpoint.localHTTPKeyConsentTarget(urlText) {consentURL=proposed}
                    pendingURL=nil
                }
            } message: { proposed in
                Text(proposed+"\n\n"+NSLocalizedString("AICompatible_HTTPKeyWarning",comment:""))
            }
            if consentURL==target {Text("AICompatible_HTTPKeyWarning").font(.caption).fixedSize(horizontal:false,vertical:true)}
        }
    }
}

@MainActor struct AIConnectionSettingsView: View {
    @StateObject private var store:AIConnectionStore
    @StateObject private var connection:AIChatGPTConnection
    @State private var error:String?
    @State private var didShowLoadFailure=false
    @State private var addCompatible=false
    @State private var editingConnections=false
    @State private var deletingConnection:AIConnectionRecord?
    private var deletionTitle:String {
        if deletingConnection?.provider == .privateCloudCompute {
            return NSLocalizedString("IrodoriL10n_Delete_PCC_connection_settings", value: "Delete PCC connection settings?", comment: "Irodori and AI interface")
        }
        let format=NSLocalizedString("AICompatible_DeleteConnectionTitle",value:"Delete “%@”?",comment:"")
        return String(format:format,deletingConnection?.name ?? "")
    }
    private let pccEligibility:Bool?
    private let compatible:AICompatibleConnection
    init(store:AIConnectionStore? = nil,connection:AIChatGPTConnection? = nil,compatible:AICompatibleConnection? = nil,pccEligibility:Bool?=nil) {
        self.pccEligibility=pccEligibility
        let store=store ?? AIConnectionEnvironment.shared.store
        _store=StateObject(wrappedValue:store)
        _connection=StateObject(wrappedValue:connection ?? AIConnectionEnvironment.shared.connection)
        self.compatible=compatible ?? (connection != nil ? AICompatibleConnection(store:store,http:AIURLSessionHTTP()) : AIConnectionEnvironment.shared.compatible)
    }
    private var hasDeletableConnections:Bool {store.records.contains(where:canDelete)}
    private func canDelete(_ row:AIConnectionRecord)->Bool {
        row.provider == .privateCloudCompute || row.provider == .openAICompatible || row.isUnregisteredChatGPT
    }
    private func isConnectionBusy(_ row: AIConnectionRecord) -> Bool {
        connection.busyID == row.id || compatible.busyID == row.id
    }
    private func deleteActionID(_ row: AIConnectionRecord) -> String {
        switch row.provider {
        case .chatGPT: return "AIChatGPTDelete"
        case .openAICompatible: return "AICompatibleDelete"
        case .privateCloudCompute: return "AIPCCDelete"
        }
    }
    private func connectionLabel(_ row:AIConnectionRecord)->some View {
        VStack(alignment:.leading) {
            Text(row.name)
            Text(row.provider == .privateCloudCompute ? NSLocalizedString("IrodoriL10n_Configured_availability_not_checked", value: "Configured (availability not checked)", comment: "Irodori and AI interface") : AIConnectionDetailView.status(row.status)).font(.caption).foregroundStyle(.secondary)
        }
    }
    private var showsEditButton: Bool { hasDeletableConnections || editingConnections }
    private var usesInlineEditButton: Bool {
        if #available(iOS 16, *), !aiForceLegacyPresentation { return false }
        return true
    }
    private var editButton: some View {
        Button(editingConnections ? "IrodoriVoice_DoneEditing" : "IrodoriVoice_EditList") {
            withAnimation { editingConnections.toggle() }
        }.accessibilityIdentifier("AIConnectionEditList")
    }
    var body:some View {
        connectionLayout(connectionList)
    }

    private var connectionList: some View {
        List {
            Section("AIConnection_RegisteredSection") {
                if usesInlineEditButton && showsEditButton { editButton }
                if store.records.isEmpty {Text("AIConnection_NoRegistered").foregroundStyle(.secondary)}
                ForEach(store.records) { row in
                    if editingConnections {
                        HStack(spacing:12) {
                            if canDelete(row) {
                                Button(role:.destructive){deletingConnection=row} label:{
                                    Image(systemName:"minus.circle.fill").foregroundStyle(.red)
                                        .frame(minWidth:44,minHeight:44)
                                }.buttonStyle(.borderless)
                                    .disabled(isConnectionBusy(row))
                                    .accessibilityLabel(Text(String(format:NSLocalizedString("AIConnection_DeleteRow",value:"Delete %@",comment:""),row.name)))
                                    .accessibilityIdentifier("AIConnectionEditDelete")
                            }
                            connectionLabel(row)
                        }
                    } else {
                        TabSafeNavigationLink {
                            AIConnectionDetailView(store:store,connection:connection,compatible:compatible,id:row.id)
                        } label: {connectionLabel(row)}
                        .accessibilityIdentifier("AIConnection-"+row.id.uuidString)
                        .swipeActions(allowsFullSwipe:false) {
                            if canDelete(row) {
                                Button(role:.destructive){deletingConnection=row}label:{Label("IrodoriL10n_Delete",systemImage:"trash")}
                                    .disabled(isConnectionBusy(row))
                                    .accessibilityIdentifier(deleteActionID(row))
                            }
                        }
                    }
                }
            }
            Section {
                Button {
                    do {_ = try store.addChatGPT();error=nil}
                    catch {self.error=AIChatGPTConnection.errorMessage(error)}
                } label:{Text("AIConnection_AddChatGPTPaid").fixedSize(horizontal:false,vertical:true).multilineTextAlignment(.leading)}.disabled(store.loadFailed).accessibilityIdentifier("AIConnectionAdd")
                if pccEligibility ?? AIPCCRegistrationEligibility.current {
                    Button(NSLocalizedString("IrodoriL10n_Add_Apple_Private_Cloud_Compute", value: "Add Apple Private Cloud Compute", comment: "Irodori and AI interface")) {
                        do {_ = try store.addPrivateCloudCompute();error=nil}
                        catch {self.error=AIChatGPTConnection.errorMessage(error)}
                    }.disabled(store.loadFailed || store.hasPrivateCloudCompute).accessibilityIdentifier("AIPCCAdd")
                }
                Button {addCompatible=true}label:{Text("AIConnection_AddCompatible").fixedSize(horizontal:false,vertical:true).multilineTextAlignment(.leading)}.disabled(store.loadFailed).accessibilityIdentifier("AICompatibleAdd")
            } header:{Text("AIConnection_AddSection")} footer:{
                Text("IrodoriL10n_Connect_using_your_ChatGPT_allowance_This_is_separate_from_pay_as_yo")
            }.disabled(editingConnections)
            Section(NSLocalizedString("IrodoriL10n_Diagnostic_logs",value:"Diagnostic logs",comment:"")) {
                TabSafeNavigationLink(NSLocalizedString("AIResponse_AllLogs",value:"All diagnostic logs on this device",comment:"")) {AIResponseLogView(connectionID:nil)}.accessibilityIdentifier("AIResponseAllLogs")
            }
        }.navigationTitle(NSLocalizedString("IrodoriL10n_AI_connections", value: "AI connections", comment: "Irodori and AI interface"))
        .onChange(of:hasDeletableConnections) { if !$0 {editingConnections=false} }
        .sheet(isPresented:$addCompatible){AICompatibleSetupView(store:store)}
        .alert(deletionTitle,isPresented:Binding(get:{deletingConnection != nil},set:{if !$0{deletingConnection=nil}}),presenting:deletingConnection) { row in
            Button("IrodoriL10n_Cancel",role:.cancel){deletingConnection=nil}
            Button("IrodoriL10n_Delete",role:.destructive){
                do {
                    guard !isConnectionBusy(row) else {
                        deletingConnection = nil
                        return
                    }
                    switch row.provider {
                    case .chatGPT: try store.removeUnregisteredChatGPT(row.id)
                    case .openAICompatible: try store.removeCompatible(row.id)
                    case .privateCloudCompute: try store.removePrivateCloudCompute(row.id)
                    }
                } catch {self.error=AIChatGPTConnection.errorMessage(error)}
                deletingConnection=nil
            }
        }message:{row in
            if row.provider == .privateCloudCompute {
                Text("IrodoriL10n_Delete_connection_settings_from_this_device_Apple_Developer_entitlem")
            } else if row.provider == .chatGPT {
                Text("AIConnection_DeleteUnregisteredChatGPTMessage")
            } else {Text("AICompatible_DeleteConnectionMessage")}
        }
        .operationErrorAlert($error, title: "IrodoriL10n_Could_not_change_connection_settings")
        .onAppear { showStoredFailure() }
        .onChange(of: store.saveNotices) { _ in showStoredFailure() }
    }

    // Keep the ToolbarContent type out of the iOS 15 screen's Body metadata.
    private func connectionLayout<Content: View>(_ content: Content) -> AnyView {
        if #available(iOS 16, *), !aiForceLegacyPresentation {
            return modernConnectionLayout(content)
        }
        return AnyView(content)
    }

    @available(iOS 16, *)
    private func modernConnectionLayout<Content: View>(_ content: Content) -> AnyView {
        AnyView(content.toolbar {
            if showsEditButton {
                ToolbarItem(placement: .primaryAction) { editButton }
            }
        })
    }

    private func showStoredFailure() {
        let notices=store.takeSaveNotices()
        if !notices.isEmpty { error=notices.joined(separator:"\n") }
        else if store.loadFailed && !didShowLoadFailure {
            didShowLoadFailure=true
            error=NSLocalizedString("IrodoriL10n_Could_not_load_connection_settings_Stopped_without_overwriting_exist", comment: "")
        }
    }
}
@MainActor struct AIConnectionDetailView: View {
    @ObservedObject var store:AIConnectionStore
    @ObservedObject var connection:AIChatGPTConnection
    @ObservedObject var compatible:AICompatibleConnection
    let id:UUID
    private enum InputField: Hashable { case name, url, key, context, timeout }
    @FocusState private var focusedInput: InputField?
    @State private var editedName=""
@State private var lastObservedName=""
@State private var editedTimeout=""
@State private var contextDraft=""
@State private var urlDraft=""
    @State private var httpKeyConsentURL:String?
@State private var keyDraft=""
    @State private var backend:AICompatibleBackend = .automatic
    @State private var clearKey=false
@State private var loaded=false
@State private var confirmNew=false
@State private var confirmSignOut=false
    @State private var signOutNotice:String?
    @State private var showingCurrentLogs=false
    @State private var recordResponses=false
    @State private var recordSuccesses=false
    @State private var recordSuccessfulRequests=false
@State private var confirmTest=false
@State private var testRunning=false
    @State private var error:String?
@State private var testResult:String?
@State private var testAlert:String?
    @State private var operation:Task<Void,Never>?
    @State private var generation=UUID()
    @State private var awakeOwner:String?
    private var row:AIConnectionRecord? {try? store.record(id)}
    private var busy:Bool{testRunning || connection.busyID != nil || compatible.busyID != nil}
    private func setResponseRecording(_ enabled:Bool) {
        do {try AIResponseRecordingPreferences.shared.set(enabled,connectionID:id.uuidString);recordResponses=enabled}
        catch {self.error=NSLocalizedString("AIResponse_SettingFailed",value:"Could not save the response recording setting.",comment:"")}
    }
    private func setSuccessRecording(_ enabled:Bool) {
        do {try AIResponseRecordingPreferences.shared.setIncludesSuccess(enabled,connectionID:id.uuidString);recordSuccesses=enabled}
        catch {self.error=NSLocalizedString("AIResponse_SettingFailed",value:"Could not save the response recording setting.",comment:"")}
    }
    private func setSuccessfulRequestRecording(_ enabled:Bool) {
        do {try AIResponseRecordingPreferences.shared.setIncludesSuccessfulRequest(enabled,connectionID:id.uuidString);recordSuccessfulRequests=enabled}
        catch {self.error=NSLocalizedString("AIResponse_SettingFailed",value:"Could not save the response recording setting.",comment:"")}
    }
    private var diagnosticLogs:some View {
                Section(NSLocalizedString("IrodoriL10n_Diagnostic_logs", value: "Diagnostic logs", comment: "Irodori and AI interface")) {
                    Toggle(NSLocalizedString(row?.provider == .privateCloudCompute ? "AIRequest_Enable":"AIResponse_Enable",value:row?.provider == .privateCloudCompute ? "Save PCC requests and responses on this device":"Save AI responses on this device",comment:""),isOn:Binding(get:{recordResponses},set:{setResponseRecording($0)})).accessibilityIdentifier("AIResponseRecording")
                    Text(NSLocalizedString(row?.provider == .privateCloudCompute ? "AIRequest_LocalHelp":"AIResponse_LocalHelp",value:row?.provider == .privateCloudCompute ? "Off by default. Sent instructions, novel text, voice candidates and responses stay on this device. No sync or automatic report attachments.":"Off by default. Responses, which may include novel excerpts, stay on this device. No sync or automatic report attachments.",comment:"")).font(.caption).accessibilityIdentifier("AIResponseRecordingHelp")
                    Toggle(NSLocalizedString("AIResponse_IncludeSuccess",value:"Also save successful responses",comment:""),isOn:Binding(get:{recordSuccesses},set:{setSuccessRecording($0)}))
                        .disabled(!recordResponses).accessibilityIdentifier("AIResponseRecordingSuccess")
                    Text(NSLocalizedString("AIResponse_SuccessHelp",value:"Requires response saving to be enabled. Successful responses share the same local storage limits and are not automatically shared.",comment:"")).font(.caption)
                    if let row,row.provider != .privateCloudCompute {
                        Toggle(NSLocalizedString("AIResponse_IncludeSuccessfulRequests",value:"Also save prompts for successful requests",comment:""),isOn:Binding(get:{recordSuccessfulRequests},set:{setSuccessfulRequestRecording($0)}))
                            .disabled(!recordResponses || !recordSuccesses).accessibilityIdentifier("AIResponseRecordingSuccessfulRequests")
                        Text(NSLocalizedString("AIResponse_SuccessfulRequestsHelp",value:"Off by default. Saved prompts can include sent instructions, novel text and candidate lists. They stay on this device and are not automatically shared.",comment:"")).font(.caption)
                    }
                    TabSafeNavigationLink(isActive:$showingCurrentLogs){AIResponseLogView(connectionID:id.uuidString)} label:{Text(NSLocalizedString("IrodoriL10n_AI_validation_failure_logs", value: "AI request diagnostic logs", comment: "Irodori and AI interface"))}
                }
    }
    static func status(_ status:AIConnectionStatus)->String {
        switch status {case .connected:return NSLocalizedString("IrodoriL10n_Connected", value: "Connected", comment: "Irodori and AI interface");case .disconnected:return NSLocalizedString("IrodoriL10n_Not_connected", value: "Not connected", comment: "Irodori and AI interface");case .reauthenticationRequired:return NSLocalizedString("IrodoriL10n_Reconnection_required", value: "Reconnection required", comment: "Irodori and AI interface")}
    }
    private var compatibleDraftClean:Bool {
        guard let row,let url=try? AICompatibleEndpoint.normalized(urlDraft) else{return false}
        do {let context=try contextValue();return row.baseURL==url.absoluteString && row.contextLimit==context && row.compatibleBackend==backend && row.localHTTPKeyConsentURL==httpKeyConsentURL && keyDraft.isEmpty && !clearKey}catch{return false}
    }
    private var testReady:Bool {row?.compatibleTestReady==true && compatibleDraftClean && !busy}
    private func contextValue()throws->Int? {
        let value=contextDraft.trimmingCharacters(in:.whitespacesAndNewlines)
        if value.isEmpty{return nil}
        guard let n=Int(value),(512...262144).contains(n) else{throw AIAnalysisError.contextLimit};return n
    }
    private func saveCompatible()throws {
        guard row?.provider == .openAICompatible else{return}
        let context=try contextValue()
        if !compatibleDraftClean {try store.updateCompatible(id,baseURL:urlDraft,key:clearKey ? "" : (keyDraft.isEmpty ? nil : keyDraft),context:context,backend:backend,allowLocalHTTPKey:httpKeyConsentURL != nil && httpKeyConsentURL==AICompatibleEndpoint.localHTTPKeyConsentTarget(urlDraft))}
        urlDraft=row?.baseURL ?? urlDraft;httpKeyConsentURL=row?.localHTTPKeyConsentURL;keyDraft="";clearKey=false
    }
    private func cancelOperation(){generation=UUID();testResult=nil;testAlert=nil;operation?.cancel();operation=nil;if connection.busyID==id{connection.cancel()};if compatible.busyID==id{compatible.cancel()};testRunning=false;if let owner=awakeOwner{AppIdleTimerCoordinator.shared.set(false,owner:owner);awakeOwner=nil}}
    private func run(_ work:@escaping()async throws->Void) {
        guard !busy else{return};error=nil;let ticket=UUID();generation=ticket
        operation=Task {do{try await work()}catch{if generation==ticket,!Task.isCancelled{self.error=AIChatGPTConnection.errorMessage(error)}}}
    }
    private func refresh() {
        do{if row?.provider == .openAICompatible{try saveCompatible()};run{if row?.provider == .chatGPT{try await connection.loadModels(id)}else{try await compatible.loadModels(id)}}}
        catch{self.error=AIChatGPTConnection.errorMessage(error)}
    }
    private func shortTest() {
        guard testReady else{return};let ticket=UUID();generation=ticket;testResult=nil;testRunning=true
        let owner="ai-connection-test-"+ticket.uuidString;awakeOwner=owner;AppIdleTimerCoordinator.shared.set(true,owner:owner)
        operation=Task {
            var result=NSLocalizedString("IrodoriL10n_Confirmed_that_the_responding_model_matches_the_selected_model", value: "Confirmed that the responding model matches the selected model.", comment: "Irodori and AI interface")
            do{try await compatible.testSelectedModel(id)}catch{result=AIChatGPTConnection.errorMessage(error)}
            guard generation==ticket,!Task.isCancelled else{return}
            AppIdleTimerCoordinator.shared.set(false,owner:owner);awakeOwner=nil;testResult=result;testRunning=false
        }
    }
    var body:some View {
        detailLayout(detailForm)
    }

    private var keyboardDoneButton: some View {
        Button("IrodoriVoice_DismissKeyboard") { focusedInput = nil }
            .accessibilityIdentifier("AIConnectionKeyboardDone")
    }

    private func detailLayout<Content: View>(_ content: Content) -> AnyView {
        if #available(iOS 16, *), !aiForceLegacyPresentation {
            return modernDetailLayout(content)
        }
        return AnyView(content.safeAreaInset(edge: .bottom, spacing: 0) {
            if focusedInput != nil {
                HStack {
                    Spacer()
                    keyboardDoneButton
                }
                .padding(8)
                .background(Color(uiColor: .systemBackground))
            }
        })
    }

    @available(iOS 16, *)
    private func modernDetailLayout<Content: View>(_ content: Content) -> AnyView {
        AnyView(content.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focusedInput != nil {
                    Spacer()
                    keyboardDoneButton
                }
            }
        })
    }

    private var detailForm: some View {
        Form {
            if let row {
                Section(NSLocalizedString("IrodoriL10n_Connection_name", value: "Connection name", comment: "Irodori and AI interface")) {TextField(NSLocalizedString("IrodoriL10n_Connection_name", value: "Connection name", comment: "Irodori and AI interface"),text:$editedName).focused($focusedInput, equals: .name).textFieldStyle(.roundedBorder).disabled(busy).accessibilityIdentifier("AIConnectionEditName")}
                if row.provider == .chatGPT {
                    Section("ChatGPT") {
                        Text(Self.status(row.status)).accessibilityIdentifier("AIConnectionStatus")
                        if row.clientID != nil {
                            Text(NSLocalizedString("IrodoriL10n_Reconnect_with_the_registered_account_and_workspace", value: "Reconnect with the registered account and workspace.", comment: "Irodori and AI interface")).font(.footnote)
                            Button("Continue with ChatGPT"){run{try await connection.connect(id)}}.disabled(busy).accessibilityIdentifier("AIConnectionReuse")
                        } else {
                            Text(NSLocalizedString("IrodoriL10n_A_new_ChatGPT_registration_is_required_Registrations_from_earlier_pr", value: "A new ChatGPT registration is required. Registrations from earlier prototypes cannot be reused automatically.", comment: "Irodori and AI interface")).font(.footnote)
                            Button(NSLocalizedString("IrodoriL10n_Start_a_new_ChatGPT_registration", value: "Start a new ChatGPT registration…", comment: "Irodori and AI interface")){confirmNew=true}.disabled(busy).accessibilityIdentifier("AIConnectionNewRegistration")
                        }
                        if row.status == .connected {Button(NSLocalizedString("IrodoriL10n_Check_connection_and_refresh_information", value: "Check connection and refresh information", comment: "Irodori and AI interface")){refresh()}.disabled(busy).accessibilityIdentifier("AIConnectionModelsRefresh")}
                        if row.clientID != nil {Button(NSLocalizedString("IrodoriL10n_Sign_out", value: "Sign out", comment: "Irodori and AI interface"),role:.destructive){confirmSignOut=true}.disabled(busy)}
                        if connection.busyID==id {ProgressView();Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){cancelOperation()}.accessibilityIdentifier("AIConnectionCancel")}
                    }
                } else if row.provider == .privateCloudCompute {
                    Section("Apple Private Cloud Compute") {
                        Text(NSLocalizedString("IrodoriL10n_Configured_connection_and_availability_not_checked", value: "Configured (connection and availability not checked)", comment: "Irodori and AI interface"))
                        Text(NSLocalizedString("IrodoriL10n_Requires_iOS_27_or_later_and_a_device_that_supports_Apple_Intelligen", value: "Requires iOS 27 or later and a device that supports Apple Intelligence. Novel text is sent to Apple's PCC only when analysis runs. This settings screen does not check the connection or prepare the model. Requests are not retried automatically, to avoid using your allowance.", comment: "Irodori and AI interface")).font(.footnote)
                    }
                } else {
                    Section("AICompatible_APIConnection") {
                        AICompatibleLabeledContent("URL"){TextField(NSLocalizedString("IrodoriL10n_HTTPS_or_local_URL", value: "HTTPS or local URL", comment: "Irodori and AI interface"),text:$urlDraft).focused($focusedInput, equals: .url).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).multilineTextAlignment(.trailing).accessibilityIdentifier("AICompatibleURL")}
                        SecureField(NSLocalizedString("IrodoriL10n_API_key_optional_only_to_change_it", value: "API key (optional, only to change it)", comment: "Irodori and AI interface"),text:$keyDraft).focused($focusedInput, equals: .key).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("AICompatibleKey")
                        Toggle(NSLocalizedString("IrodoriL10n_Delete_saved_API_key", value: "Delete saved API key", comment: "Irodori and AI interface"),isOn:$clearKey)
                        Picker(NSLocalizedString("IrodoriL10n_Server_type", value: "Server type", comment: "Irodori and AI interface"),selection:$backend){ForEach(AICompatibleBackend.allCases,id:\.self){Text($0.label).tag($0)}}.pickerStyle(.menu).accessibilityIdentifier("AICompatibleBackend")
                        AICompatibleHTTPKeyOption(urlText:urlDraft,consentURL:$httpKeyConsentURL)
                        Text("AICompatible_PreviousKeyNotRetained").font(.caption)
                    }.disabled(busy)
                    Section {
                        Button(NSLocalizedString("IrodoriL10n_Check_connection_and_refresh_information", value: "Check connection and refresh information", comment: "Irodori and AI interface")){refresh()}.disabled(busy).accessibilityIdentifier("AICompatibleModels")
                        Button(NSLocalizedString("IrodoriL10n_Test_selected_model_with_a_short_message", value: "Test selected model with a short message", comment: "Irodori and AI interface")){confirmTest=true}.disabled(!testReady).accessibilityIdentifier("AICompatibleTest")
                        if !row.compatibleTestReady || !compatibleDraftClean{Text(NSLocalizedString("IrodoriL10n_First_refresh_connection_information_and_select_a_model", value: "First refresh connection information and select a model.", comment: "Irodori and AI interface")).font(.caption)}
                        if compatible.busyID==id && !testRunning {ProgressView();Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){cancelOperation()}}
                    }
                }
                Section(NSLocalizedString("IrodoriL10n_Model_to_use", value: "Model to use", comment: "Irodori and AI interface")) {
                    Picker(NSLocalizedString("IrodoriL10n_Model", value: "Model", comment: "Irodori and AI interface"),selection:Binding(get:{row.modelID},set:{value in update{$0.selectModel(value)}})) {
                        Text(NSLocalizedString("IrodoriL10n_Select_a_model", value: "Select a model", comment: "Irodori and AI interface")).tag("")
                        ForEach(row.models){Text($0.name).tag($0.id)}
                    }.pickerStyle(.menu).disabled(busy || row.models.isEmpty || (row.provider == .openAICompatible && (!compatibleDraftClean || row.validatedCompatibleIdentity != row.compatibleSettingsIdentity))).accessibilityIdentifier("AIConnectionModel")
                    if let selected=row.models.first(where:{$0.id==row.modelID}),!selected.efforts.isEmpty {
                        Picker(NSLocalizedString("IrodoriL10n_Reasoning_effort", value: "Reasoning effort", comment: "Irodori and AI interface"),selection:Binding(get:{row.effort ?? ""},set:{value in update{$0.effort=value.isEmpty ? nil : value}})) {
                            Text(NSLocalizedString("IrodoriL10n_Model_default", value: "Model default", comment: "Irodori and AI interface")).tag("");ForEach(selected.efforts,id:\.self){Text($0).tag($0)}
                        }.pickerStyle(.menu).disabled(busy).accessibilityIdentifier("AIConnectionEffort")
                    }
                }
                Section(NSLocalizedString("IrodoriL10n_Context_b6fbd0", value: "Context", comment: "Irodori and AI interface")) {
                    AICompatibleLabeledContent(NSLocalizedString("IrodoriL10n_Fallback_context_limit_optional", value: "Fallback context limit (optional)", comment: "Irodori and AI interface")) {TextField(NSLocalizedString("IrodoriL10n_Not_specified", value: "Not specified", comment: "Irodori and AI interface"),text:$contextDraft).focused($focusedInput, equals: .context).textFieldStyle(.roundedBorder).keyboardType(.numberPad).multilineTextAlignment(.trailing).accessibilityIdentifier(row.provider == .chatGPT ? "AIChatGPTContextFallback" : "AICompatibleContextFallback")}.disabled(busy)
                    Text(String(format: NSLocalizedString("IrodoriL10n_Effective_context_tokens_nSource_nServer_type", value: "Effective context: %@ tokens\nSource: %@\nServer type: %@", comment: "Irodori and AI interface"), String(describing: row.effectiveCapacity().context), String(describing: row.effectiveCapacity().source), String(describing: row.provider == .privateCloudCompute ? "Apple PCC" : (row.provider == .chatGPT ? "ChatGPT" : row.compatibleBackend.label))))
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).accessibilityIdentifier("AIConnectionEffectiveContext")
                        .onTapGesture { focusedInput = nil }
                }
                Section {
                    AICompatibleLabeledContent(NSLocalizedString("IrodoriL10n_Wait_time_minutes", value: "Wait time (minutes)", comment: "Irodori and AI interface")){TextField(NSLocalizedString("IrodoriL10n_min", value: "min", comment: "Irodori and AI interface"),text:$editedTimeout).focused($focusedInput, equals: .timeout).textFieldStyle(.roundedBorder).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityIdentifier("AIInferenceTimeoutMinutes")}.disabled(busy)
                } header: {
                    Text("IrodoriL10n_Inference_timeout")
                        .accessibilityIdentifier("AIInferenceTimeoutHeader")
                        .onTapGesture { focusedInput = nil }
                }
                diagnosticLogs

            }
        }.aiDismissKeyboardOnScroll().navigationTitle(String(format: NSLocalizedString("AIConnection_DetailTitle", value: "AI connections (%@)", comment: "Irodori and AI interface"), row?.name ?? "")).navigationBarTitleDisplayMode(.inline)
            .onSubmit { focusedInput = nil }
            .onChange(of: backend) { _ in focusedInput = nil }
            .operationErrorAlert($error, title: "IrodoriL10n_Could_not_change_connection_settings")
            .operationErrorAlert($signOutNotice, title: "IrodoriL10n_Sign_out")
            .onAppear{recordResponses=AIResponseRecordingPreferences.shared.isEnabled(connectionID:id.uuidString);recordSuccesses=AIResponseRecordingPreferences.shared.includesSuccess(connectionID:id.uuidString);recordSuccessfulRequests=AIResponseRecordingPreferences.shared.includesSuccessfulRequest(connectionID:id.uuidString);if !loaded{editedName=row?.name ?? "";lastObservedName=editedName;editedTimeout=String(row?.inferenceTimeoutMinutes ?? 3);contextDraft=row?.contextLimit.map(String.init) ?? "";urlDraft=row?.baseURL ?? "";httpKeyConsentURL=row?.localHTTPKeyConsentURL;backend=row?.compatibleBackend ?? .automatic;loaded=true}}
            .onChange(of:AICompatibleEndpoint.localHTTPKeyConsentTarget(urlDraft)){target in
                if httpKeyConsentURL != target {httpKeyConsentURL=nil}
            }
            .onChange(of:row?.name){value in let next=value ?? "";if editedName==lastObservedName{editedName=next};lastObservedName=next}
            .onDisappear {
                guard !showingCurrentLogs else{return}
                if loaded,!testRunning {store.saveNameDraft(editedName,id:id);store.saveInferenceTimeoutDraft(editedTimeout,id:id);if row?.provider != .openAICompatible{store.saveContextFallbackDraft(contextDraft,id:id)}else{do{try saveCompatible()}catch{store.reportDetailSaveFailure()}}}
                keyDraft="";cancelOperation()
            }
            .onReceive(NotificationCenter.default.publisher(for:UIApplication.willResignActiveNotification)){_ in if testRunning{cancelOperation()}}
            .sheet(isPresented:Binding(get:{testRunning},set:{if !$0 && testRunning{cancelOperation()}}),onDismiss:{if let result=testResult{testAlert=result;testResult=nil}}) {
                VStack(spacing:24){Text(NSLocalizedString("IrodoriL10n_Checking_connection", value: "Checking connection", comment: "Irodori and AI interface")).font(.headline);ProgressView();Text(NSLocalizedString("IrodoriL10n_Keep_this_screen_open", value: "Keep this screen open.", comment: "Irodori and AI interface")).font(.footnote);Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface")){cancelOperation()}.accessibilityIdentifier("AIConnectionTestCancel")}.padding(24).interactiveDismissDisabled(true)
            }
            .alert(NSLocalizedString("IrodoriL10n_Connection_test", value: "Connection test", comment: "Irodori and AI interface"),isPresented:Binding(get:{testAlert != nil},set:{if !$0{testAlert=nil}})){Button("OK"){testAlert=nil}}message:{Text(testAlert ?? "")}
            .alert(NSLocalizedString("IrodoriL10n_Send_a_short_test_message", value: "Send a short test message?", comment: "Irodori and AI interface"),isPresented:$confirmTest){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Send_and_test", value: "Send and test", comment: "Irodori and AI interface")){shortTest()}}message:{Text(String(format: NSLocalizedString("IrodoriL10n_Destination_nModel_nOnly_a_short_test_message_will_be_sent_Novel_tex", value: "Destination: %@\nModel: %@\nOnly a short test message will be sent. Novel text will not be sent.", comment: "Irodori and AI interface"), String(describing: row?.baseURL ?? ""), String(describing: row?.modelID ?? "")))}
            .alert(NSLocalizedString("IrodoriL10n_A_new_ChatGPT_registration_may_be_added", value: "A new ChatGPT registration may be added", comment: "Irodori and AI interface"),isPresented:$confirmNew){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Register_and_connect", value: "Register and connect", comment: "Irodori and AI interface")){run{try await connection.connect(id,allowNewRegistration:true)}}}message:{Text(NSLocalizedString("IrodoriL10n_A_new_registration_will_be_added_in_ChatGPT_Registrations_from_earli", value: "A new registration will be added in ChatGPT. Registrations from earlier prototypes cannot be reused automatically. Continue only if you agree to add one.", comment: "Irodori and AI interface"))}

            .alert(NSLocalizedString("IrodoriL10n_Sign_out_555023", value: "Sign out?", comment: "Irodori and AI interface"),isPresented:$confirmSignOut){Button(NSLocalizedString("IrodoriL10n_Cancel", value: "Cancel", comment: "Irodori and AI interface"),role:.cancel){};Button(NSLocalizedString("IrodoriL10n_Sign_out", value: "Sign out", comment: "Irodori and AI interface"),role:.destructive){run{try await connection.signOut(id);self.signOutNotice=connection.message}}}message:{Text(NSLocalizedString("IrodoriL10n_Credentials_will_be_deleted_from_this_device_The_registration_ID_is", value: "Credentials will be deleted from this device. The registration ID is kept for reconnection.", comment: "Irodori and AI interface"))}
    }
    private func update(_ change:(inout AIConnectionRecord)->Void){guard var row else{return};change(&row);do{try store.update(row)}catch{self.error=AIChatGPTConnection.errorMessage(error)}}
}

#if DEBUG && targetEnvironment(simulator)
// Isolated UI fixture: only synthetic in-memory credentials, no production Keychain or network.
@MainActor enum AIConnectionUIFixture {
    final class HTTP:AIConnectionHTTP {
        func send(_ request:URLRequest)async throws->(Data,Int) {
            if request.url!.path.hasSuffix("/api/v1/models"){return(Data(),404)}
            if request.url!.path=="/v1/models"{
                if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingUnauthorized") { return (Data(), 401) }
                return(try JSONSerialization.data(withJSONObject:["data":[["id":"fixture-compatible"]],"default_model":"fixture-compatible"]),200)}
            if request.url!.path.hasSuffix("/chat/completions") {
                try await Task.sleep(nanoseconds:ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingSlow") ? 30_000_000_000 : 1_500_000_000)
                return(try JSONSerialization.data(withJSONObject:["model":"fixture-compatible","choices":[["finish_reason":"stop","message":["content":"Connection test OK."]]]]),200)
            }
            let body:[String:Any] = ["models":[["slug":"fixture-a","display_name":"検証モデルA","visibility":"list","supported_reasoning_levels":[["effort":"low"],["effort":"high"]]],["slug":"fixture-b","display_name":"検証モデルB","visibility":"list"]]]
            return(try JSONSerialization.data(withJSONObject:body),200)
        }
    }
    final class Browser:AIConnectionBrowser {
        var pending:CheckedContinuation<[URLQueryItem],Error>?
        func authorize(makeURL:@escaping(URL)throws->URL)async throws->[URLQueryItem]{throw CancellationError()}
        func cancel(){pending?.resume(throwing:CancellationError());pending=nil}
    }
    static func root()->UIViewController {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets())
        let service=AIChatGPTConnection(store:store,http:HTTP(),browser:Browser())
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingCompatible") {
            let id=try! store.addCompatible(baseURL:"https://fixture.invalid",key:"")
            var row=try! store.record(id);row.models=[.init(id:"fixture-compatible",name:"fixture-compatible",efforts:[])];row.modelID="fixture-compatible";row.status = .connected;try! store.update(row)
        }
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingModels") {
            let id=try! store.add(name:"検証用ChatGPT",clientID:"oaiapp_synthetic_ui")
            var row=try! store.record(id);row.subject="synthetic-ui";row.status = .connected
            row.models=[.init(id:"fixture-a",name:"検証モデルA",efforts:["low","high"]),.init(id:"fixture-b",name:"検証モデルB",efforts:[])];row.modelID="fixture-a";try! store.update(row)
        }
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingRecordedResponse"),let row=store.records.first {
            try! AIResponseRecordingPreferences.shared.set(true,connectionID:row.id.uuidString)
            AIResponseLogStore.shared.record(model:"synthetic",reason:"evidence-filtered",response:"{\"people\":[{\"candidate_id\":\"p-bad\",\"name\":\"RAW_RESPONSE_ONLY_MARKER\",\"evidence\":\"synthetic quotation\"}]}",connectionID:row.id.uuidString,details:["nonFatal":"true","excludedCount":"1"],filteredCandidates:[.init(candidateID:"p-bad",reason:.nameMissing)])
        }
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingRecordedSuccess"),let row=store.records.first {
            try! AIResponseRecordingPreferences.shared.set(true,connectionID:row.id.uuidString)
            try! AIResponseRecordingPreferences.shared.setIncludesSuccess(true,connectionID:row.id.uuidString)
            AIResponseLogStore.shared.recordSuccess(model:"synthetic",response:"{\"people\":[{\"candidate_id\":\"SUCCESS_RESPONSE_ONLY_MARKER\",\"name\":\"Synthetic person\",\"evidence\":\"Synthetic person said\"}]}",sourceHash:"",range:nil,connectionID:row.id.uuidString)
        }
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingRecordedPCCRequest") {
            let id=try! store.addPrivateCloudCompute()
            try! AIResponseRecordingPreferences.shared.set(true,connectionID:id.uuidString)
            let prompt=AIAnalysisPrompt(system:"SYNTHETIC_SENT_INSTRUCTIONS",user:"{\"page_text\":\"SYNTHETIC_SENT_TEXT\",\"voice_candidates\":[{\"candidate_id\":\"v-0123456789abcdef01234567\"}]}",outputBudget:512)
            AIResponseLogStore.shared.record(model:"apple-pcc",reason:"voice-candidate-id",response:"SYNTHETIC_RECEIVED_RESPONSE",connectionID:id.uuidString,details:["candidateID":"synthetic-person"],request:prompt)
        }
        if ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingLogs"),let row=store.records.first {
            try! AIResponseLogStore.shared.clear()
            AIResponseLogStore.shared.record(model:"same-model",reason:"this-connection",response:"Synthetic local response",connectionID:row.id.uuidString)
            AIResponseLogStore.shared.record(model:"same-model",reason:"other-connection",response:"Synthetic other response",connectionID:UUID().uuidString)
            AIResponseLogStore.shared.record(model:"same-model",reason:"legacy-unassigned",response:"Synthetic legacy response")
        }
        return UINavigationController(rootViewController:UIHostingController(rootView:AIConnectionSettingsView(store:store,connection:service,compatible:AICompatibleConnection(store:store,http:HTTP()),pccEligibility:ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingPCCEligible") ? true : ProcessInfo.processInfo.arguments.contains("-AIConnectionTestingPCCIneligible") ? false : nil)))
    }
}
#endif
