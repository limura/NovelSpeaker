import Foundation
import Combine

@MainActor protocol AIConnectionHTTP {
    func send(_ request:URLRequest) async throws -> (Data,Int)
    func sendMetadata(_ request:URLRequest) async throws -> (Data,Int)
}
extension AIConnectionHTTP {
    func sendMetadata(_ request:URLRequest)async throws->(Data,Int){try await send(request)}
}
@MainActor final class AIURLSessionHTTP: AIConnectionHTTP {
    private let session:URLSession
    private let protocolClasses:[AnyClass]?
    static let metadataTimeoutPolicy:(request:TimeInterval,resource:TimeInterval)=(3,5)
    private static func isInferenceURL(_ url:URL)->Bool {
        ["/chat/completions","/responses","/messages"].contains(where:url.path.hasSuffix)
    }
    static func timeoutPolicy(for url:URL,inferenceTimeout:TimeInterval=180)->(request:TimeInterval,resource:TimeInterval) {
        if Self.isInferenceURL(url) {return(inferenceTimeout,inferenceTimeout)}
        return(30,90)
    }
    private static func makeSession(request:TimeInterval,resource:TimeInterval,protocolClasses:[AnyClass]?=nil)->URLSession {
        let c=URLSessionConfiguration.ephemeral;c.protocolClasses=protocolClasses;c.urlCache=nil;c.httpCookieStorage=nil;c.urlCredentialStorage=nil;c.httpShouldSetCookies=false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData;c.timeoutIntervalForRequest=request;c.timeoutIntervalForResource=resource
        return URLSession(configuration:c,delegate:AIChatGPTNoRedirects(),delegateQueue:nil)
    }
    init(protocolClasses:[AnyClass]?=nil) {
        self.protocolClasses=protocolClasses
        session=Self.makeSession(request:30,resource:90,protocolClasses:protocolClasses)
    }
    func send(_ request:URLRequest) async throws ->(Data,Int) {
        let policy=Self.timeoutPolicy(for:request.url!,inferenceTimeout:request.timeoutInterval)
        let inference=Self.isInferenceURL(request.url!)
        return try await perform(request,policy:policy,dedicated:inference)
    }
    func sendMetadata(_ request:URLRequest)async throws->(Data,Int){try await perform(request,policy:Self.metadataTimeoutPolicy,dedicated:true)}
    private func perform(_ request:URLRequest,policy:(request:TimeInterval,resource:TimeInterval),dedicated:Bool)async throws->(Data,Int) {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        guard policy.request.isFinite,policy.request>0 else{throw AIConnectionError.invalid_timeout}
        var bounded=request;bounded.timeoutInterval=policy.request
        let target=dedicated ? Self.makeSession(request:policy.request,resource:policy.resource,protocolClasses:protocolClasses) : session
        defer{if dedicated{target.invalidateAndCancel()}}
        let (bytes,response)=try await target.bytes(for:bounded)
        guard let response=response as? HTTPURLResponse else{throw AIConnectionError.unexpected_http}
        var data=Data()
        for try await byte in bytes {try Task.checkCancellation();guard data.count<2_000_000 else{throw AIConnectionError.response_too_large};data.append(byte)}
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        return(data,response.statusCode)
    }
}
@MainActor protocol AIConnectionBrowser {
    func authorize(makeURL:@escaping(URL)throws->URL) async throws -> [URLQueryItem]
    func cancel()
}
struct AIChatGPTDiscovery {
    let authorize:URL,token:URL,jwks:URL,revoke:URL
    init(_ data:Data)throws {
        let d=try AIChatGPTCore.json(data)
        guard d["issuer"] as? String==AIChatGPTCore.issuer else{throw AIConnectionError.invalid_discovery}
        func url(_ key:String)throws->URL {
            guard let value=d[key] as? String,let u=URL(string:value),u.scheme=="https",u.host=="auth.openai.com",u.user==nil,u.password==nil,u.port==nil,u.fragment==nil,u.query==nil else{throw AIConnectionError.invalid_discovery};return u
        }
        authorize=try url("authorization_endpoint");token=try url("token_endpoint");jwks=try url("jwks_uri");revoke=try url("revocation_endpoint")
    }
}
@MainActor final class AIChatGPTConnection: ObservableObject {
    @Published private(set) var busyID:UUID?
    @Published private(set) var message:String?
    let store:AIConnectionStore
    private let http:AIConnectionHTTP
    private let browser:AIConnectionBrowser
    private var generation=UUID()
    // Verifier injection is for synthetic tests; production always uses the audited RS256 verifier.
    private let verify:(String,[String:Any],String,String?,TimeInterval)throws->AIChatGPTIdentity
    init(store:AIConnectionStore,http:AIConnectionHTTP,browser:AIConnectionBrowser,
         verify:@escaping(String,[String:Any],String,String?,TimeInterval)throws->AIChatGPTIdentity = {try AIChatGPTCore.verify($0,jwks:$1,clientID:$2,nonce:$3,now:$4)}) {
        self.store=store;self.http=http;self.browser=browser;self.verify=verify
    }
    func cancel() {generation=UUID();browser.cancel();busyID=nil}
    private func check(_ ticket:UUID)throws {try Task.checkCancellation();guard ticket==generation else{throw CancellationError()}}
    private func start(_ id:UUID)throws->UUID {try StorefrontFeaturePolicy.requireOptionalFeatures();guard busyID==nil else{throw AIConnectionError.busy};generation=UUID();busyID=id;message=nil;return generation}
    private func finish(_ ticket:UUID) {if ticket==generation{busyID=nil}}
    private func fetch(_ request:URLRequest,ticket:UUID)async throws->Data {
        let (data,status)=try await http.send(request);try check(ticket)
        guard status==200 else {
            if status==401 || status==403 {throw AIConnectionError.reauthentication_required}
            if let object=try? AIChatGPTCore.json(data),object["error"] as? String=="invalid_grant" {throw AIConnectionError.reauthentication_required}
            throw AIConnectionError.unexpected_http
        };return data
    }
    private func discovery(_ ticket:UUID)async throws->AIChatGPTDiscovery {
        try AIChatGPTDiscovery(await fetch(URLRequest(url:URL(string:AIChatGPTCore.issuer+"/.well-known/openid-configuration")!),ticket:ticket))
    }
    static func authorizationURL(endpoint:URL,callback:URL,clientID:String?,allowNew:Bool,host:String,state:String,nonce:String,verifier:String,idHint:String?)throws->URL {
        guard callback.scheme=="http",callback.host=="127.0.0.1",callback.path=="/auth/callback",callback.port != nil else{throw AIConnectionError.invalid_callback}
        guard clientID != nil || allowNew else{throw AIConnectionError.registration_required}
        if let clientID {guard AIConnectionStore.validClient(clientID) else{throw AIConnectionError.invalid_client}}
        var q=["client_id":clientID ?? "dynamic_agent_client","ext_agent_host_id":host,"response_type":"code","redirect_uri":callback.absoluteString,
               "scope":AIChatGPTCore.scopes,"resource":AIChatGPTCore.resource,"state":state,"nonce":nonce,"code_challenge_method":"S256","code_challenge":AIChatGPTCore.challenge(verifier)]
        if clientID==nil{q["agent_name_hint"]=NSLocalizedString("IrodoriL10n_NovelSpeaker", value: "NovelSpeaker", comment: "Irodori and AI interface")}else if let idHint{q["id_token_hint"]=idHint}
        var c=URLComponents(url:endpoint,resolvingAgainstBaseURL:false)!;c.queryItems=q.sorted{$0.key<$1.key}.map{.init(name:$0.key,value:$0.value)}
        guard let url=c.url else{throw AIConnectionError.invalid_discovery};return url
    }
    private func tokenRequest(_ endpoint:URL,_ fields:[String:String])->URLRequest {
        var r=URLRequest(url:endpoint);r.httpMethod="POST";r.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type");r.httpBody=AIChatGPTCore.form(fields);return r
    }
    private func decodeTokens(_ data:Data,client:String,subject:String?,old:AIConnectionTokens?)throws->AIConnectionTokens {
        let d=try AIChatGPTCore.json(data)
        guard let access=d["access_token"] as? String,!access.isEmpty,access.count<=100_000,
              let refresh=(d["refresh_token"] as? String) ?? old?.refresh,!refresh.isEmpty,refresh.count<=100_000,
              let id=d["id_token"] as? String,!id.isEmpty,id.count<=100_000,
              (d["token_type"] as? String)?.lowercased()=="bearer",
              let life=d["expires_in"] as? Double,life.isFinite,life>0 else{throw AIConnectionError.invalid_token_response}
        let scopes=(d["scope"] as? String)?.split(separator:" ").map(String.init) ?? old?.scopes ?? []
        guard scopes.contains("chatgpt.tokens.use.direct") else{throw AIConnectionError.sharing_not_granted}
        return .init(clientID:client,subject:subject,access:access,refresh:refresh,idToken:id,expiry:Date().addingTimeInterval(life),scopes:scopes,pendingVerificationAt:Date())
    }
    func connect(_ id:UUID,allowNewRegistration:Bool=false)async throws {
        let row=try store.record(id)
        guard row.provider == .chatGPT else{throw AIConnectionError.invalid_client}
        guard row.clientID != nil || allowNewRegistration else{throw AIConnectionError.registration_required}
        let ticket=try start(id);defer{finish(ticket)}
        do {
            let discovery=try await discovery(ticket)
            let state=try AIChatGPTCore.random(),nonce=try AIChatGPTCore.random(),verifier=try AIChatGPTCore.random(),host=try store.hostID()
            let old=try store.tokens(id)
            let hint=(old?.clientID==row.clientID && old?.subject==row.subject) ? old?.idToken : nil
            var callbackURL:URL?
            let items=try await browser.authorize { callback in
                callbackURL=callback
                return try Self.authorizationURL(endpoint:discovery.authorize,callback:callback,clientID:row.clientID,allowNew:allowNewRegistration,host:host,state:state,nonce:nonce,verifier:verifier,idHint:hint)
            }
            try check(ticket)
            guard let callbackURL else{throw AIConnectionError.invalid_callback}
            switch try AIChatGPTCore.parseCallback(items,expectedState:state,savedClientID:row.clientID) {
            case .denied:throw AIConnectionError.access_denied
            case .authorized(let code,let client):
                // Save issued registration before exchange. A failed exchange must not cause a new registration on retry.
                var current=try store.record(id);current.clientID=client;try store.update(current)
                let tokenData=try await fetch(tokenRequest(discovery.token,["grant_type":"authorization_code","client_id":client,"code":code,"code_verifier":verifier,"redirect_uri":callbackURL.absoluteString,"resource":AIChatGPTCore.resource]),ticket:ticket)
                var credentials=try decodeTokens(tokenData,client:client,subject:row.subject,old:nil)
                let keys=try AIChatGPTCore.json(await fetch(URLRequest(url:discovery.jwks),ticket:ticket))
                let identity=try verify(credentials.idToken,keys,client,nonce,Date().timeIntervalSince1970)
                guard row.subject==nil || row.subject==identity.subject else{throw AIConnectionError.account_mismatch}
                try check(ticket);credentials.subject=identity.subject;credentials.pendingVerificationAt=nil
                try store.saveTokens(credentials,id:id)
                current.subject=identity.subject;current.status = .connected
                store.applyInitialAccountName(identity.name,to:&current)
                try store.update(current)
            }
        } catch {if ticket==generation{message=Self.errorMessage(error)};throw error}
    }
    private func authorizedTokens(_ id:UUID,ticket:UUID)async throws->AIConnectionTokens {
        let row=try store.record(id)
        guard row.status == .connected,let client=row.clientID,let subject=row.subject,
              var tokens=try store.tokens(id),tokens.clientID==client,tokens.subject==subject else{throw AIConnectionError.reauthentication_required}
        if tokens.pendingVerificationAt==nil && tokens.expiry.timeIntervalSinceNow>60 {return tokens}
        let discovery=try await discovery(ticket)
        if tokens.pendingVerificationAt==nil {
            let data=try await fetch(tokenRequest(discovery.token,["grant_type":"refresh_token","client_id":client,"refresh_token":tokens.refresh,"resource":AIChatGPTCore.resource]),ticket:ticket)
            tokens=try decodeTokens(data,client:client,subject:subject,old:tokens)
            try store.saveTokens(tokens,id:id) // encrypted rotation checkpoint; not yet usable
        }
        let keys=try AIChatGPTCore.json(await fetch(URLRequest(url:discovery.jwks),ticket:ticket))
        let verified=try verify(tokens.idToken,keys,client,nil,(tokens.pendingVerificationAt ?? Date()).timeIntervalSince1970)
        guard verified.subject==subject else{throw AIConnectionError.account_mismatch}
        tokens.pendingVerificationAt=nil;try store.saveTokens(tokens,id:id);return tokens
    }
    func loadModels(_ id:UUID)async throws {
        let ticket=try start(id);defer{finish(ticket)}
        do {
            let tokens=try await authorizedTokens(id,ticket:ticket)
            var r=URLRequest(url:URL(string:AIChatGPTCore.resource+"/models")!);r.setValue("Bearer "+tokens.access,forHTTPHeaderField:"Authorization")
            let models=try AIConnectionModel.catalog(await fetch(r,ticket:ticket))
            var row=try store.record(id);row.updateModels(models);try store.update(row)
        } catch {
            if ticket==generation {
                if let e=error as? AIConnectionError,[AIConnectionError.reauthentication_required,.account_mismatch,.invalid_id_token,.invalid_token_response,.sharing_not_granted].contains(e) {
                    var row=try store.record(id);row.status = .reauthenticationRequired;try store.update(row)
                }
                message=Self.errorMessage(error)
            };throw error
        }
    }
    func complete(_ id:UUID,prompt:AIAnalysisPrompt,timeout:TimeInterval?=nil,
                  onDiagnostic:((String)->Void)?=nil, diagnostics:AIResponseLogStore?=nil)async throws->String {
        let ticket=try start(id);defer{finish(ticket)}
        let row=try store.record(id)
        guard row.provider == .chatGPT,!row.modelID.isEmpty,let model=row.models.first(where:{$0.id==row.modelID}) else{throw AIAnalysisError.noModel}
        let tokens=try await authorizedTokens(id,ticket:ticket)
        var body:[String:Any]=["model":row.modelID,"instructions":prompt.system,"input":[["role":"user","content":prompt.user]],"store":false,"stream":true]
        if let effort=row.effort {
            guard model.efforts.contains(effort) else{throw AIAnalysisError.noModel}
            body["reasoning"]=["effort":effort]
        }
        var request=URLRequest(url:URL(string:AIChatGPTCore.resource+"/responses")!)
        request.timeoutInterval=timeout ?? row.inferenceTimeoutSeconds
        request.httpMethod="POST";request.setValue("Bearer "+tokens.access,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type");request.setValue("text/event-stream",forHTTPHeaderField:"Accept")
        request.httpBody=try JSONSerialization.data(withJSONObject:body)
        let logStore=diagnostics ?? AIResponseLogStore.shared
        var attemptedDiagnostic=false
        // Track only this request, not the most recent log of a connection.
        func record(_ reason:String,_ response:String,sourceHash:String="",details:[String:String]?=nil) {
            attemptedDiagnostic=true
            if let id=logStore.record(model:row.modelID,reason:reason,response:response,sourceHash:sourceHash,connectionID:row.id.uuidString,details:details) {
                onDiagnostic?(id)
            }
        }
        var receivedResponse="",receivedBytes=0
        do {
        let (data,status)=try await http.send(request);receivedBytes=data.count;receivedResponse=(200..<300).contains(status) ? "" : AIResponseLogStore.visibleReply(data);try check(ticket)
        try AICompatibleConnection.checkHTTP(data,status:status)
        var stream=AISSEBytes()
        do{for byte in data{try stream.push(byte)}}catch {
            record(stream.failureCode ?? AISafeError.code(error),stream.outputText,sourceHash:AIAnalysisSnapshot.digest(prompt.user))
            if ["context_length_exceeded","context_window_exceeded"].contains(stream.failureCode ?? ""){throw AIAnalysisError.contextLimit}
            if stream.failureCode=="max_output_tokens"{throw AIAnalysisError.outputLimit}
            throw error
        }
        let text:String
        do {text=try stream.finish()}catch {
            record(stream.refusalText.isEmpty ? AISafeError.code(error) : "refusal",stream.refusalText.isEmpty ? stream.outputText : stream.refusalText,sourceHash:AIAnalysisSnapshot.digest(prompt.user))
            if !stream.refusalText.isEmpty{throw AIAnalysisError.refusal};throw error
        }
        receivedResponse=text
        guard stream.model==row.modelID else{throw AIAnalysisError.modelMismatch};guard try store.record(id).analysisIdentity==row.analysisIdentity else{throw AIAnalysisError.stale};return text
        } catch {
            if !(error is CancellationError), !attemptedDiagnostic {
                record(AIResponseLogStore.failureReason(error),receivedResponse,details:["receivedBytes":String(receivedBytes)])
            }
            throw error
        }
    }
    func signOut(_ id:UUID)async throws {
        let ticket=try start(id);defer{finish(ticket)}
        let tokens=try store.tokens(id);var revoked=tokens==nil
        if let tokens {
            do {let d=try await discovery(ticket);_ = try await fetch(tokenRequest(d.revoke,["token":tokens.refresh,"token_type_hint":"refresh_token","client_id":tokens.clientID]),ticket:ticket);revoked=true}
            catch {try check(ticket)}
        }
        try check(ticket);try store.signOutLocally(id)
        message=revoked ? NSLocalizedString("IrodoriL10n_Signed_out_The_registration_ID_is_kept_for_reconnection", value: "Signed out. The registration ID is kept for reconnection.", comment: "Irodori and AI interface") : NSLocalizedString("IrodoriL10n_Credentials_were_removed_from_this_device_Remote_revocation_could_no", value: "Credentials were removed from this device. Remote revocation could not be confirmed. You can disconnect in ChatGPT settings. The registration ID is kept.", comment: "Irodori and AI interface")
    }
    static func errorMessage(_ error:Error)->String {
        if let context=error as? AIAnalysisFailureContext{return errorMessage(context.underlying)}
        if let error=error as? AIPCCRegistrationError{return error.localizedDescription}
        if let error=error as? AIResponseValidationError{return error.localizedDescription}
        if let error=error as? AIAnalysisError{return error.localizedDescription}
        if let error=error as? AIPCCError{return error.localizedDescription}
        if let error=error as? URLError,error.code == .timedOut{return NSLocalizedString("IrodoriL10n_Communication_with_AI_timed_out_Check_the_connection_s_wait_time_and", value: "Communication with AI timed out. Check the connection's wait time and network status.", comment: "Irodori and AI interface")}
        if let error=error as? CharacterAliasError{return error.localizedDescription}
        if let storage = error as? FixedChapterDialogueAssignments.Failure,
           case .capacityExceeded = storage {return storage.localizedDescription}
        if error is CancellationError{return NSLocalizedString("IrodoriL10n_Connection_operation_cancelled", value: "Connection operation cancelled.", comment: "Irodori and AI interface")}
        switch error as? AIConnectionError {
        case .sse_server_incomplete,.sse_missing_completed,.incomplete_stream:return NSLocalizedString("IrodoriL10n_The_AI_stream_did_not_complete_Unprocessed_dialogue_was_not_applied", value: "The AI stream did not complete. Unprocessed dialogue was not applied as unknown speakers. Review the received response in the AI validation failure log.", comment: "Irodori and AI interface")
        case .sse_invalid_json,.sse_invalid_utf8,.sse_invalid_content_type:return NSLocalizedString("IrodoriL10n_The_AI_stream_format_is_invalid_Processing_stopped_before_response_J", value: "The AI stream format is invalid. Processing stopped before response JSON validation.", comment: "Irodori and AI interface")
        case .response_too_large:return NSLocalizedString("IrodoriL10n_The_AI_response_exceeded_the_receive_size_limit_Review_the_received", value: "The AI response exceeded the receive size limit. Review the received portion in the AI validation failure log.", comment: "Irodori and AI interface")
        case .sse_server_error,.sse_server_failed:return NSLocalizedString("IrodoriL10n_The_AI_server_reported_a_generation_failure_Check_the_AI_validation", value: "The AI server reported a generation failure. Check the AI validation failure log.", comment: "Irodori and AI interface")
        case .registration_required:return NSLocalizedString("IrodoriL10n_This_connection_has_no_reusable_registration_Start_by_confirming_a_n", value: "This connection has no reusable registration. Start by confirming a new registration.", comment: "Irodori and AI interface")
        case .account_mismatch:return NSLocalizedString("IrodoriL10n_The_account_does_not_match_the_registered_account_Connect_with_the_o", value: "The account does not match the registered account. Connect with the original account.", comment: "Irodori and AI interface")
        case .reauthentication_required:return NSLocalizedString("IrodoriL10n_Authentication_expired_or_was_revoked_Reconnect_with_the_same_regist", value: "Authentication expired or was revoked. Reconnect with the same registration ID.", comment: "Irodori and AI interface")
        case .invalid_client:return NSLocalizedString("IrodoriL10n_The_registration_ID_is_invalid_or_already_registered", value: "The registration ID is invalid or already registered.", comment: "Irodori and AI interface")
        case .invalid_name:return NSLocalizedString("IrodoriL10n_Enter_a_connection_name_of_1_100_characters", value: "Enter a connection name of 1–100 characters.", comment: "Irodori and AI interface")
        case .storage_failed:return NSLocalizedString("IrodoriL10n_Could_not_save_connection_settings_securely", value: "Could not save connection settings securely.", comment: "Irodori and AI interface")
        case .busy:return NSLocalizedString("IrodoriL10n_Another_connection_operation_is_in_progress", value: "Another connection operation is in progress.", comment: "Irodori and AI interface")
        case .access_denied:return NSLocalizedString("IrodoriL10n_Connection_to_ChatGPT_was_not_authorized", value: "Connection to ChatGPT was not authorized.", comment: "Irodori and AI interface")
        default:return NSLocalizedString("IrodoriL10n_Could_not_complete_the_connection_Check_network_status_and_permissio", value: "Could not complete the connection. Check network status and permissions, then try again. A new registration was not created automatically.", comment: "Irodori and AI interface")
        }
    }
}
