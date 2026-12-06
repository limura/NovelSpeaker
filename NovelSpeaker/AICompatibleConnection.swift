import Foundation
import Combine

enum AICompatibleEndpoint {
    private static let geminiHost="generativelanguage.googleapis.com"
    private static let geminiOpenAIPath="/v1beta/openai"

    static func isGeminiOpenAI(_ url:URL)->Bool {
        url.scheme=="https" && url.host?.lowercased()==geminiHost && (url.port==nil || url.port==443) && url.path==geminiOpenAIPath
    }

    static func normalized(_ raw:String)throws->URL {
        guard var c=URLComponents(string:raw.trimmingCharacters(in:.whitespacesAndNewlines)),
              let scheme=c.scheme?.lowercased(),["http","https"].contains(scheme),let host=c.host,!host.isEmpty,
              c.user==nil,c.password==nil,c.query==nil,c.fragment==nil else{throw AIAnalysisError.invalidEndpoint}
        c.scheme=scheme
        if scheme=="http",!isLocal(host){throw AIAnalysisError.invalidEndpoint}
        var path=c.percentEncodedPath
        while path.hasSuffix("/"){path.removeLast()}
        if scheme=="https",host.lowercased()==geminiHost,c.port==nil || c.port==443,
           path==geminiOpenAIPath || path==geminiOpenAIPath+"/v1" {
            // Also recover values saved by the old /v1 normalizer.
            path=geminiOpenAIPath
        } else if !path.hasSuffix("/v1"){path+="/v1"}
        c.percentEncodedPath=path
        guard let u=c.url else{throw AIAnalysisError.invalidEndpoint};return u
    }
    static func isLocal(_ host:String)->Bool {
        let h=host.lowercased()
        if h=="localhost" || h=="::1" || h=="[::1]" || h.hasSuffix(".local"){return true}
        let octets=h.split(separator:".",omittingEmptySubsequences:false)
        guard octets.count==4 else{return false}
        let parts=octets.compactMap { octet -> Int? in
            guard let value=Int(octet),(0...255).contains(value),String(value)==octet else{return nil}
            return value
        }
        guard parts.count==4 else{return false}
        return parts[0]==127 || parts[0]==10 || (parts[0]==172 && (16...31).contains(parts[1])) || (parts[0]==192 && parts[1]==168)
    }
    private static func isLoopback(_ host:String)->Bool {
        ["localhost","127.0.0.1","::1","[::1]"].contains(host.lowercased())
    }
    static func localHTTPKeyConsentTarget(_ url:URL)->String? {
        guard url.scheme=="http",let host=url.host,isLocal(host),!isLoopback(host) else{return nil}
        return url.absoluteString
    }
    static func localHTTPKeyConsentTarget(_ raw:String)->String? {
        guard let url=try? normalized(raw) else{return nil}
        return localHTTPKeyConsentTarget(url)
    }
    static func keyPermitted(_ url:URL,consentURL:String?=nil)->Bool {
        if url.scheme=="https" {return true}
        guard url.scheme=="http",let host=url.host else{return false}
        if isLoopback(host) {return true}
        return localHTTPKeyConsentTarget(url).map{$0==consentURL} ?? false
    }
}
enum AICompatibleBackend:String,Codable,CaseIterable {
    case automatic,standard,lmStudio,claudeMessages
    var probesLMStudio:Bool {self == .automatic || self == .lmStudio}
    var label:String {switch self{case .automatic:return NSLocalizedString("IrodoriL10n_Automatic", value: "Automatic", comment: "Irodori and AI interface");case .standard:return NSLocalizedString("IrodoriL10n_Standard_OpenAI_compatible", value: "Standard OpenAI-compatible", comment: "Irodori and AI interface");case .lmStudio:return "LM Studio";case .claudeMessages:return NSLocalizedString("AICompatible_ClaudeMessages",value:"Claude Messages compatible",comment:"")}}
}
struct AIServerCapacity:Codable,Equatable {
    let endpoint:String,modelID:String
    let selection:AICompatibleBackend
    let observedAt:Date
    let context:Int?
    // Only a documented adapter may supply an output ceiling. Context is not an output ceiling.
    var outputLimit:Int? = nil
}
struct AIEffectiveCapacity:Equatable {
    let context:Int
    var outputLimit:Int? = nil
    let source:String
}
protocol AICompatibleMetadataAdapter {
    func url(base:URL)throws->URL
    func loadedContext(_ data:Data,selected:String)throws->Int?
}
struct AILMStudioMetadataAdapter:AICompatibleMetadataAdapter {
    func url(base:URL)throws->URL {
        guard var c=URLComponents(url:base,resolvingAgainstBaseURL:false),c.percentEncodedPath.hasSuffix("/v1") else{throw AIAnalysisError.invalidEndpoint}
        c.percentEncodedPath=String(c.percentEncodedPath.dropLast(3))+"/api/v1/models"
        guard let result=c.url,result.scheme==base.scheme,result.host==base.host,result.port==base.port else{throw AIAnalysisError.invalidEndpoint}
        return result
    }
    func loadedContext(_ data:Data,selected:String)throws->Int? {
        guard data.count<=2_000_000,let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],let rows=root["models"] as? [[String:Any]],!rows.isEmpty,rows.count<=500 else{throw AIConnectionError.invalid_catalog}
        var keys=Set<String>(),exact:[Int]=[],byKey:[Int]=[],keyMatch=false
        for row in rows {
            guard let key=row["key"] as? String,!key.isEmpty,key.count<=200,keys.insert(key).inserted,
                  let type=row["type"] as? String,["llm","embedding","decision"].contains(type),let loaded=row["loaded_instances"] as? [[String:Any]],loaded.count<=32 else{throw AIConnectionError.invalid_catalog}
            var ids=Set<String>(),contexts:[Int]=[]
            for instance in loaded {
                guard let id=instance["id"] as? String,!id.isEmpty,ids.insert(id).inserted,
                      let config=instance["config"] as? [String:Any],let n=config["context_length"] as? NSNumber,
                      CFGetTypeID(n) != CFBooleanGetTypeID(),n.doubleValue.rounded()==n.doubleValue,(1...1_000_000).contains(n.intValue) else{throw AIConnectionError.invalid_catalog}
                contexts.append(n.intValue)
                if type=="llm",id==selected{exact.append(n.intValue)}
            }
            if key==selected,type=="llm"{keyMatch=true;byKey=contexts}
        }
        if exact.count==1{return exact[0]}
        if !exact.isEmpty{return nil}
        return keyMatch && byKey.count==1 ? byKey[0] : nil
    }
}

@MainActor final class AICompatibleConnection:ObservableObject {
    @Published private(set) var busyID:UUID?
    let store:AIConnectionStore
    private let http:AIConnectionHTTP
    private var generation=UUID()
    init(store:AIConnectionStore,http:AIConnectionHTTP){self.store=store;self.http=http}
    func cancel(){generation=UUID();busyID=nil}
    private func start(_ id:UUID)throws->UUID{try StorefrontFeaturePolicy.requireOptionalFeatures();guard busyID==nil else{throw AIConnectionError.busy};generation=UUID();busyID=id;return generation}
    private func check(_ ticket:UUID)throws{try Task.checkCancellation();guard ticket==generation else{throw CancellationError()}}
    private func request(_ id:UUID,path:String,query:[URLQueryItem]=[],body:[String:Any]?=nil)throws->URLRequest {
        let row=try store.record(id)
        guard row.provider == .openAICompatible,let raw=row.baseURL else{throw AIAnalysisError.invalidEndpoint}
        let base=try AICompatibleEndpoint.normalized(raw)
        guard var destination=URLComponents(url:base.appendingPathComponent(path),resolvingAgainstBaseURL:false) else{throw AIAnalysisError.invalidEndpoint}
        if !query.isEmpty{destination.queryItems=query}
        guard let url=destination.url else{throw AIAnalysisError.invalidEndpoint}
        var r=URLRequest(url:url);r.setValue("application/json",forHTTPHeaderField:"Accept")
        let claude=row.compatibleBackend == .claudeMessages
        if claude {r.setValue("2023-06-01",forHTTPHeaderField:"anthropic-version")}
        if let key=try store.apiKey(id),!key.isEmpty {
            guard AICompatibleEndpoint.keyPermitted(base,consentURL:row.localHTTPKeyConsentURL) else{throw AIAnalysisError.localHTTPKeyNotAllowed}
            if claude {r.setValue(key,forHTTPHeaderField:"x-api-key")}
            else {r.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")}
        }
        if let body {r.httpMethod="POST";r.setValue("application/json",forHTTPHeaderField:"Content-Type");r.httpBody=try JSONSerialization.data(withJSONObject:body)}
        return r
    }
    static func checkHTTP(_ data:Data,status:Int)throws {
        if status==401 || status==403{throw AIAnalysisError.authentication}
        if status==429{throw AIAnalysisError.quota}
        guard status==200 else {
            let d=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
            let e=d?["error"] as? [String:Any]
            let code=e?["code"] as? String ?? ""
            let message=(e?["message"] as? String ?? d?["error"] as? String ?? "").lowercased()
            if ["context_length_exceeded","context_window_exceeded"].contains(code) || message.contains("context length") || message.contains("context size") {throw AIAnalysisError.contextLimit}
            throw AIAnalysisError.serverRejected
        }
    }
    func loadModels(_ id:UUID)async throws {
        let ticket=try start(id);defer{if generation==ticket{busyID=nil}}
        var initial=try store.record(id);initial.validatedCompatibleIdentity=nil;try store.update(initial)
        let identity=initial.compatibleSettingsIdentity
        var models:[AIConnectionModel]=[],cursor:String?
        var seenCursors=Set<String>()
        let claude=initial.compatibleBackend == .claudeMessages
        repeat {
            let query=cursor.map{[URLQueryItem(name:"after_id",value:$0)]} ?? []
            let (data,status)=try await http.send(request(id,path:"models",query:query))
            try check(ticket);try Self.checkHTTP(data,status:status)
            guard try store.record(id).compatibleSettingsIdentity==identity else{throw AIAnalysisError.stale}
            guard let d=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  let rows=d["data"] as? [[String:Any]],rows.count<=500-models.count else{throw AIConnectionError.invalid_catalog}
            for model in rows {
                guard let modelID=model["id"] as? String,!modelID.isEmpty,modelID.count<=200 else{throw AIConnectionError.invalid_catalog}
                if let architecture=model["architecture"] as? [String:Any],let output=architecture["output_modalities"] as? [String],!output.contains("text"){continue}
                let defaultModel=AIConnectionModel.explicitDefault(model["is_default"]) || (d["default_model"] as? String)==modelID
                let displayName=claude ? (model["display_name"] as? String).flatMap{(!$0.isEmpty && $0.count<=200) ? $0 : nil} : nil
                models.append(.init(id:modelID,name:displayName ?? modelID,efforts:[],isDefault:defaultModel))
            }
            cursor=nil
            if claude,d["has_more"] as? Bool==true {
                guard let next=d["last_id"] as? String,!next.isEmpty,next.count<=200,
                      seenCursors.count<20,seenCursors.insert(next).inserted else{throw AIConnectionError.invalid_catalog}
                cursor=next
            }
        } while cursor != nil
        guard Set(models.map(\.id)).count==models.count else{throw AIConnectionError.invalid_catalog}
        var row=try store.record(id);guard row.compatibleSettingsIdentity==identity else{throw AIAnalysisError.stale}
        row.updateModels(models);row.status = .connected;row.validatedCompatibleIdentity=identity;try store.update(row)
        let capacity=try await optionalCapacity(row);try check(ticket)
        guard try store.record(id).analysisIdentity==row.analysisIdentity else{throw AIAnalysisError.stale}
        row.runtimeCapacity=capacity;try store.update(row)
    }
    private func optionalCapacity(_ row:AIConnectionRecord)async throws->AIServerCapacity? {
        guard row.provider == .openAICompatible,row.compatibleBackend.probesLMStudio,let raw=row.baseURL else{return nil}
        do {
            let base=try AICompatibleEndpoint.normalized(raw),adapter=AILMStudioMetadataAdapter()
            let host=base.host?.lowercased() ?? ""
            guard !AICompatibleEndpoint.isGeminiOpenAI(base) else{return nil}
            // Suppress server-specific probes at OpenAI; this does not identify a backend.
            guard host != "openai.com",!host.hasSuffix(".openai.com"),host != "chatgpt.com",!host.hasSuffix(".chatgpt.com") else{return nil}
            var request=URLRequest(url:try adapter.url(base:base));request.setValue("application/json",forHTTPHeaderField:"Accept")
            if let key=try store.apiKey(row.id),!key.isEmpty {
                guard AICompatibleEndpoint.keyPermitted(base,consentURL:row.localHTTPKeyConsentURL) else{throw AIAnalysisError.localHTTPKeyNotAllowed}
                request.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
            }
            let (data,status)=try await http.sendMetadata(request);try Task.checkCancellation()
            guard status==200 else{return nil}
            let context=try adapter.loadedContext(data,selected:row.modelID)
            return .init(endpoint:raw,modelID:row.modelID,selection:row.compatibleBackend,observedAt:Date(),context:context)
        }catch {
            try Task.checkCancellation()
            if (error as NSError).domain==NSURLErrorDomain,(error as NSError).code==NSURLErrorCancelled{throw CancellationError()}
            return nil // Optional metadata never disables standard compatible inference.
        }
    }
    func prepareCapacity(_ id:UUID,force:Bool=false)async throws->AIEffectiveCapacity {
        let ticket=try start(id);defer{if generation==ticket{busyID=nil}}
        var row=try store.record(id)
        if !force,row.hasFreshRuntimeCapacity(),row.runtimeCapacity?.context != nil,let observed=row.runtimeCapacity?.observedAt,Date().timeIntervalSince(observed)<=5{return row.effectiveCapacity()}
        let capacity=try await optionalCapacity(row);try check(ticket)
        guard try store.record(id).analysisIdentity==row.analysisIdentity else{throw AIAnalysisError.stale}
        row.runtimeCapacity=capacity;try store.update(row);return row.effectiveCapacity()
    }
    func complete(_ id:UUID,prompt:AIAnalysisPrompt,timeout:TimeInterval?=nil,
                  onDiagnostic:((String)->Void)?=nil, diagnostics:AIResponseLogStore?=nil)async throws->String {
        let ticket=try start(id);defer{if generation==ticket{busyID=nil}}
        let row=try store.record(id)
        guard !row.modelID.isEmpty,row.models.contains(where:{$0.id==row.modelID}) else{throw AIAnalysisError.noModel}
        let claude=row.compatibleBackend == .claudeMessages
        let body:[String:Any]=claude
            ? ["model":row.modelID,"system":prompt.system,"messages":[["role":"user","content":prompt.user]],"max_tokens":prompt.outputBudget,"stream":false]
            : ["model":row.modelID,"messages":[["role":"system","content":prompt.system],["role":"user","content":prompt.user]],"max_tokens":prompt.outputBudget,"stream":false]
        var inference=try request(id,path:claude ? "messages" : "chat/completions",body:body)
        inference.timeoutInterval=timeout ?? row.inferenceTimeoutSeconds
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
        let (data,status)=try await http.send(inference);receivedBytes=data.count;receivedResponse=AIResponseLogStore.visibleReply(data);try check(ticket);try Self.checkHTTP(data,status:status)
        guard let d=try JSONSerialization.jsonObject(with:data) as? [String:Any],d["model"] as? String==row.modelID else{throw AIAnalysisError.modelMismatch}
        if claude {
            let stop=d["stop_reason"] as? String
            if stop=="max_tokens" {throw AIAnalysisError.outputLimit}
            if stop=="refusal" {throw AIAnalysisError.refusal}
            guard stop=="end_turn",d["type"] as? String=="message",d["role"] as? String=="assistant",
                  let content=d["content"] as? [[String:Any]],content.allSatisfy({ block in
                      switch block["type"] as? String {
                      case "text": return block["text"] is String
                      case "thinking","redacted_thinking": return true
                      default: return false
                      }
                  }) else{throw AIAnalysisError.incomplete}
            let text=content.filter{$0["type"] as? String=="text"}.compactMap{$0["text"] as? String}.joined()
            guard !text.isEmpty,text.utf8.count<=200_000 else{throw AIAnalysisError.incomplete}
            guard try store.record(id).analysisIdentity==row.analysisIdentity else{throw AIAnalysisError.stale}
            return text
        }
        if let choices=d["choices"] as? [[String:Any]],choices.count==1 {
            let message=choices[0]["message"] as? [String:Any] ?? [:]
            if let refusal=message["refusal"] as? String,!refusal.isEmpty{record("refusal",refusal);throw AIAnalysisError.refusal}
            if choices[0]["finish_reason"] as? String=="length"{record("output-limit",message["content"] as? String ?? "");throw AIAnalysisError.outputLimit}
        }
        guard let choices=d["choices"] as? [[String:Any]],choices.count==1,choices[0]["finish_reason"] as? String=="stop",
              let message=choices[0]["message"] as? [String:Any],let text=message["content"] as? String,!text.isEmpty,text.utf8.count<=200_000 else{throw AIAnalysisError.incomplete}
        guard try store.record(id).analysisIdentity==row.analysisIdentity else{throw AIAnalysisError.stale};return text
        } catch {
            if !(error is CancellationError), !attemptedDiagnostic {
                record(AIResponseLogStore.failureReason(error),receivedResponse,details:["receivedBytes":String(receivedBytes)])
            }
            throw error
        }
    }
    func testSelectedModel(_ id:UUID)async throws {
        _ = try await complete(id,prompt:.init(system:NSLocalizedString("IrodoriL10n_This_is_a_connection_test", value: "This is a connection test.", comment: "Irodori and AI interface"),user:"Reply with exactly: Connection test OK.",outputBudget:512))
    }
}
@MainActor final class AIConfiguredAnalysisClient:AITextCompleting {
    let store:AIConnectionStore,id:UUID,identity:String
    var diagnosticConnectionID:String?{id.uuidString}
    var recordsResponseBody:Bool{true}
    let recordsRequestBody:Bool
    var supportsSuccessfulRequestDiagnostics:Bool {!recordsRequestBody}
    var diagnosticModel:String{(try? store.record(id).modelID) ?? "unknown"}
    let timeout:TimeInterval
    let chatGPT:AIChatGPTConnection,compatible:AICompatibleConnection
    init(store:AIConnectionStore,id:UUID,chatGPT:AIChatGPTConnection,compatible:AICompatibleConnection)throws {
        self.store=store;self.id=id;self.identity=try store.record(id).analysisIdentity;self.timeout=try store.record(id).inferenceTimeoutSeconds;self.chatGPT=chatGPT;self.compatible=compatible;self.recordsRequestBody=try store.record(id).provider == .privateCloudCompute
    }
    func prepareCapacity(fallback:Int)async throws->AIEffectiveCapacity {
        let row=try store.record(id);guard row.analysisIdentity==identity else{throw AIAnalysisError.stale}
        let capacity = row.provider == .openAICompatible ? try await compatible.prepareCapacity(id) : row.effectiveCapacity()
        guard try store.record(id).analysisIdentity==identity else{throw AIAnalysisError.stale};return capacity
    }
    func complete(_ prompt:AIAnalysisPrompt)async throws->String {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let row=try store.record(id);guard row.analysisIdentity==identity else{throw AIAnalysisError.stale}
        let value:String
        var diagnosticID:String?
        do {
            switch row.provider {
            case .privateCloudCompute:value=try await AIPCCConnection.complete(prompt,timeout:timeout,connectionID:id.uuidString)
            case .chatGPT:value=try await chatGPT.complete(id,prompt:prompt,timeout:timeout,onDiagnostic:{diagnosticID=$0})
            case .openAICompatible:value=try await compatible.complete(id,prompt:prompt,timeout:timeout,onDiagnostic:{diagnosticID=$0})
            }
        } catch {
            // Context-limit responses must still reach the runner's chunk splitter.
            guard let diagnosticID,!(error is CancellationError),
                  (error as? AIAnalysisError) != .contextLimit else {throw error}
            let context=error as? AIAnalysisFailureContext
            throw AIAnalysisFailureContext(underlying:context?.underlying ?? error,
                                           resetDate:context?.resetDate,diagnosticLogID:diagnosticID)
        }
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        guard try store.record(id).analysisIdentity==identity else{throw AIAnalysisError.stale};return value
    }
}


// PCC is deliberately lazy: creating settings or planning chunks never constructs a model.
enum AIPCCError: Error, LocalizedError, Equatable {
    case unsupportedOS, unavailable, quota, timeout, rejected, guardrailViolation, refusal, contextSizeExceeded, network, serviceUnavailable
    var errorDescription:String? {
        switch self {
        case .unsupportedOS:return NSLocalizedString("IrodoriL10n_Private_Cloud_Compute_requires_iOS_27_or_later", value: "Private Cloud Compute requires iOS 27 or later.", comment: "Irodori and AI interface")
        case .unavailable:return NSLocalizedString("IrodoriL10n_Private_Cloud_Compute_is_unavailable_Check_Apple_Intelligence_settin", value: "Private Cloud Compute is unavailable. Check Apple Intelligence settings and signing on this device.", comment: "Irodori and AI interface")
        case .quota:return NSLocalizedString("IrodoriL10n_The_Private_Cloud_Compute_allowance_has_been_reached_Check_the_reset", value: "The Private Cloud Compute allowance has been reached. Check the reset time in diagnostic logs. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .timeout:return NSLocalizedString("IrodoriL10n_Private_Cloud_Compute_timed_out_Requests_are_not_retried_automatical", value: "Private Cloud Compute timed out. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .guardrailViolation:return NSLocalizedString("IrodoriL10n_Apple_PCC_rejected_this_analysis_request_through_its_safety_checks_N", value: "Apple PCC rejected this analysis request through its safety checks. No results were received. Check the AI validation failure log. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .refusal:return NSLocalizedString("IrodoriL10n_Apple_PCC_refused_to_answer_Check_the_AI_validation_failure_log_for", value: "Apple PCC refused to answer. Check the AI validation failure log for details. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .contextSizeExceeded:return NSLocalizedString("IrodoriL10n_Apple_PCC_s_context_limit_was_exceeded_Check_the_AI_validation_failu", value: "Apple PCC's context limit was exceeded. Check the AI validation failure log. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .network:return NSLocalizedString("IrodoriL10n_Could_not_communicate_with_Apple_PCC_Check_the_AI_validation_failure", value: "Could not communicate with Apple PCC. Check the AI validation failure log. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .serviceUnavailable:return NSLocalizedString("IrodoriL10n_Apple_PCC_is_currently_unavailable_Check_the_AI_validation_failure_l", value: "Apple PCC is currently unavailable. Check the AI validation failure log. Requests are not retried automatically.", comment: "Irodori and AI interface")
        case .rejected:return NSLocalizedString("IrodoriL10n_The_Private_Cloud_Compute_request_failed_Check_the_diagnostic_log_wh", value: "The Private Cloud Compute request failed. Check the diagnostic log.", comment: "Irodori and AI interface")
        }
    }
}
@MainActor enum AIPCCConnection {
    typealias Operation = @MainActor (AIAnalysisPrompt) async throws -> String
    static func complete(_ prompt:AIAnalysisPrompt, timeout:TimeInterval, operation:@escaping Operation) async throws -> String {
        try Task.checkCancellation()
        guard timeout.isFinite,timeout>0 else{throw AIPCCError.timeout}
        return try await withThrowingTaskGroup(of:String.self) { group in
            defer{group.cancelAll()}
            group.addTask{try await operation(prompt)}
            group.addTask{
                // Chunk sleeps avoid overflowing UInt64 for user-entered long timeouts.
                var remaining=timeout
                while remaining>0 {let step=min(remaining,3600);try await Task.sleep(nanoseconds:UInt64(step*1_000_000_000));remaining-=step}
                throw AIPCCError.timeout
            }
            let result=try await group.next()!
            try Task.checkCancellation()
            guard !result.isEmpty,result.utf8.count<=200_000 else{throw AIAnalysisError.incomplete}
            return result
        }
    }
    // Pure error classification: synthetic errors can exercise this without constructing PCC.
    static func diagnose(_ error:Error)->(mapped:Error,fields:[String:String]) {
        let ns=error as NSError
        var fields=["domain":String(ns.domain.prefix(128)),"code":String(ns.code)]
        if error is CancellationError {fields["kind"]="cancelled";return (CancellationError(),fields)}
        if let known=error as? AIPCCError {
            fields["kind"]=String(describing:known)
            return (known,fields)
        }
        #if canImport(FoundationModels) && compiler(>=6.4)
        if #available(iOS 27,macOS 27,*) {return diagnoseSDK(error,fields:fields)}
        #endif
        fields["kind"]="other";return (AIPCCError.rejected,fields)
    }
    @discardableResult static func recordFailure(fields:[String:String],connectionID:String?,logStore:AIResponseLogStore?=nil,request:AIAnalysisPrompt?=nil)->String? {
        // Explicit allowlist prevents accidental request/response or NSError description logging.
        let allowed=Set(["kind","domain","code","resetDate","requestID","elapsedMs"])
        let safe=fields.filter{allowed.contains($0.key)}
        return (logStore ?? AIResponseLogStore.shared).record(model:"apple-pcc",reason:"PCC-"+(safe["kind"] ?? "other"),response:"",connectionID:connectionID,details:safe,request:request)
    }
    static func complete(_ prompt:AIAnalysisPrompt,timeout:TimeInterval,connectionID:String?=nil) async throws -> String {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let requestID=UUID().uuidString
        return try await completeRecordingFailures(prompt,timeout:timeout,connectionID:connectionID,requestID:requestID) { value,submitted in
            #if canImport(FoundationModels) && compiler(>=6.4)
            if #available(iOS 27,macOS 27,*) {return try await generate(value,requestID:requestID,onSubmit:submitted)}
            #endif
            throw AIPCCError.unsupportedOS
        }
    }
    /// Marks submission immediately before passing the application prompt to SDK respond().
    /// Availability/quota failures before that point must not claim that input was sent.
    static func completeRecordingFailures(_ prompt:AIAnalysisPrompt,timeout:TimeInterval,connectionID:String?,logStore:AIResponseLogStore?=nil,requestID:String=UUID().uuidString,operation:@escaping @MainActor (AIAnalysisPrompt,@escaping @MainActor ()->Void) async throws->String) async throws->String {
        var submitted=false
        let start=ProcessInfo.processInfo.systemUptime
        do {
            return try await complete(prompt,timeout:timeout,operation:{try await operation($0,{submitted=true})})
        } catch {
            let diagnostic=diagnose(error)
            var fields=diagnostic.fields
            fields["requestID"]=requestID
            fields["elapsedMs"]=String(Int((ProcessInfo.processInfo.systemUptime-start)*1000))
            let logID=error is CancellationError ? nil : recordFailure(fields:fields,connectionID:connectionID,logStore:logStore,request:submitted ? prompt:nil)
            AppInformationLogger.AddLog(message:"PCC error",appendix:fields,isForDebug:true)
            if error is CancellationError{throw error}
            let resetDate=fields["resetDate"].flatMap{ISO8601DateFormatter().date(from:$0)}
            throw AIAnalysisFailureContext(underlying:diagnostic.mapped,resetDate:resetDate,diagnosticLogID:logID)
        }
    }
}

#if canImport(FoundationModels) && compiler(>=6.4)
import FoundationModels
@available(iOS 27,macOS 27,*)
extension AIPCCConnection {
    private static func diagnoseSDK(_ error:Error,fields initial:[String:String])->(mapped:Error,fields:[String:String]) {
        var fields=initial
        var mapped:Error=AIPCCError.rejected
        func reset(_ date:Date?)->String{date.map{ISO8601DateFormatter().string(from:$0)} ?? "unknown"}
        if let pcc=error as? PrivateCloudComputeLanguageModel.Error {
            switch pcc {
            case .quotaLimitReached(let state):fields["kind"]="quota";fields["resetDate"]=reset(state.resetDate);mapped=AIPCCError.quota
            case .networkFailure:fields["kind"]="network";mapped=AIPCCError.network
            case .serviceUnavailable:fields["kind"]="serviceUnavailable";mapped=AIPCCError.serviceUnavailable
            @unknown default:fields["kind"]="unknownPCC"
            }
        } else if let generation=error as? LanguageModelError {
            switch generation {
            case .contextSizeExceeded:fields["kind"]="contextSizeExceeded";mapped=AIPCCError.contextSizeExceeded
            case .rateLimited(let state):fields["kind"]="rateLimited";fields["resetDate"]=reset(state.resetDate);mapped=AIPCCError.quota
            case .guardrailViolation:fields["kind"]="guardrailViolation";mapped=AIPCCError.guardrailViolation
            case .refusal:fields["kind"]="refusal";mapped=AIPCCError.refusal
            case .timeout:fields["kind"]="timeout";mapped=AIPCCError.timeout
            default:fields["kind"]="generation"
            }
        } else {fields["kind"]="other"}
        return (mapped,fields)
    }
    private static func generate(_ prompt:AIAnalysisPrompt,requestID:String,onSubmit:@MainActor ()->Void) async throws -> String {
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        try Task.checkCancellation()
        let start=ProcessInfo.processInfo.systemUptime
        func log(_ event:String,_ fields:[String:String]=[:]) {
            var values=fields;values["requestID"]=requestID
            values["elapsedMs"]=String(Int((ProcessInfo.processInfo.systemUptime-start)*1000))
            AppInformationLogger.AddLog(message:"PCC "+event,appendix:values,isForDebug:true)
        }
        func reset(_ date:Date?)->String{date.map{ISO8601DateFormatter().string(from:$0)} ?? "unknown"}
        // Only reached after an explicit analysis action; never prewarm or probe here.
        let model=PrivateCloudComputeLanguageModel()
        func status(_ event:String) {
            let availability:String
            switch model.availability {
            case .available:availability="available"
            case .unavailable(.deviceNotEligible):availability="deviceNotEligible"
            case .unavailable(.systemNotReady):availability="systemNotReady"
            @unknown default:availability="unknown"
            }
            let quota=model.quotaUsage
            let quotaState:String
            switch quota.status {
            case .belowLimit(let state):quotaState=state.isApproachingLimit ? "approachingLimit" : "belowLimit"
            case .limitReached:quotaState="limitReached"
            @unknown default:quotaState="unknown"
            }
            log(event,["availability":availability,"quota":quotaState,"resetDate":reset(quota.resetDate)])
        }
        status("start")
        log("input",["messageCount":"2","systemBytes":String(prompt.system.utf8.count),"userBytes":String(prompt.user.utf8.count),"outputBudget":String(prompt.outputBudget)])
        defer{status("end")}
        guard model.isAvailable else{throw AIPCCError.unavailable}
        guard !model.quotaUsage.isLimitReached else{throw AIPCCError.quota}
        let session=LanguageModelSession(model:model,instructions:prompt.system)
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        onSubmit()
        let response=try await session.respond(to:prompt.user,options:GenerationOptions(samplingMode:nil,maximumResponseTokens:prompt.outputBudget))
        // The caller records only failed/filtered replies after checking the
        // connection's current local consent. Do not emit successful content here.
        try Task.checkCancellation()
        try StorefrontFeaturePolicy.requireOptionalFeatures()
        let usage=response.usage
        log("success",["inputTokens":String(usage.input.totalTokenCount),"cachedTokens":String(usage.input.cachedTokenCount),"outputTokens":String(usage.output.totalTokenCount),"reasoningTokens":String(usage.output.reasoningTokenCount)])
        return response.content
    }
}
#endif


// TEMPORARY PCC diagnosis, explicitly requested by the user. Console only: do not
// route successful replies through AppInformationLogger or files. Only actual
// failed/filtered responses may reach the opt-in AIResponseLogStore in the caller.
enum AIPCCResponseConsole {
    static func emit(_ text:String,requestID:String,write:(String)->Void={Swift.print($0)}) {
        #if DEBUG
        let limit=768 // Keeps both text blocks and base64 lines below usual console line limits.
        var chunks:[String]=[],current="",size=0
        for scalar in text.unicodeScalars {
            let value=String(scalar),bytes=value.utf8.count
            if size+bytes>limit,!current.isEmpty {chunks.append(current);current="";size=0}
            current.unicodeScalars.append(scalar);size+=bytes
        }
        if !current.isEmpty || chunks.isEmpty {chunks.append(current)}
        let digest=AIAnalysisSnapshot.digest(text)
        write("[PCC_RAW_RESPONSE_BEGIN requestID=\(requestID) utf8Bytes=\(text.utf8.count) parts=\(chunks.count) sha256=\(digest)]")
        write("[PCC_RAW_RESPONSE_NOTICE] TEMPORARY DEBUG CONSOLE ONLY. May contain novel excerpts. BASE64 parts reconstruct exact UTF-8; concatenate decoded parts in order and verify bytes/SHA256.")
        var offset=0
        for (index,chunk) in chunks.enumerated() {
            let bytes=Data(chunk.utf8),part="\(index+1)/\(chunks.count)"
            // This printable single line survives embedded newlines/control characters.
            write("[PCC_RAW_RESPONSE_BASE64 requestID=\(requestID) part=\(part) offset=\(offset) bytes=\(bytes.count)] "+bytes.base64EncodedString())
            // Human-readable original text; framing newlines are not part of the response.
            write("[PCC_RAW_RESPONSE_TEXT requestID=\(requestID) part=\(part)]\n"+chunk+"\n[PCC_RAW_RESPONSE_TEXT_END requestID=\(requestID) part=\(part)]")
            offset+=bytes.count
        }
        write("[PCC_RAW_RESPONSE_END requestID=\(requestID) utf8Bytes=\(offset) parts=\(chunks.count) sha256=\(digest)]")
        #endif
    }
}
