import Foundation
import Security
import Combine

// Provider routing must never silently fall back to another or paid endpoint.
enum AIConnectionProvider: String, Codable { case chatGPT, openAICompatible, privateCloudCompute }
enum AIConnectionStatus: String, Codable { case disconnected, connected, reauthenticationRequired }
struct AIConnectionModel: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let efforts: [String]
    var isDefault: Bool? = nil
    static func explicitDefault(_ raw:Any?)->Bool {
        guard let value=raw as? NSNumber,CFGetTypeID(value)==CFBooleanGetTypeID() else{return false};return value.boolValue
    }
    static func catalog(_ data: Data) throws -> [Self] {
        let root=try AIChatGPTCore.json(data)
        guard let rows = root["models"] as? [[String:Any]], rows.count <= 500 else { throw AIConnectionError.invalid_catalog }
        var result: [Self] = []
        for row in rows where row["visibility"] as? String == "list" {
            guard let id=row["slug"] as? String, !id.isEmpty, id.count<=200,
                  let name=row["display_name"] as? String, !name.isEmpty, name.count<=200 else { throw AIConnectionError.invalid_catalog }
            // Capabilities are optional account-catalog metadata, never inferred from a model name.
            let raw = row["supported_reasoning_levels"] as? [[String:Any]]
            let known = Set(["none","minimal","low","medium","high","xhigh","max","ultra"])
            let efforts = (raw ?? []).compactMap { $0["effort"] as? String }.filter { known.contains($0) }
            result.append(Self(id:id,name:name,efforts:Array(NSOrderedSet(array:efforts)) as? [String] ?? [],isDefault:(Self.explicitDefault(row["is_default"]) || (root["default_model_slug"] as? String)==id) ? true : nil))
        }
        guard Set(result.map(\.id)).count == result.count else { throw AIConnectionError.invalid_catalog }
        return result
    }
}
struct AIConnectionRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    // nil means a pre-onboarding record whose manually entered name must be preserved.
    var automaticallyNamed: Bool? = nil
    var automaticAccountNameApplied: Bool? = nil
    var provider: AIConnectionProvider = .chatGPT
    // A client is bound to its registered workspace. Subject alone (or email) must not merge clients.
    var baseURL: String? = nil
    var contextLimit: Int? = nil
    // Permission is bound to the exact normalized destination and stays on this device.
    var localHTTPKeyConsentURL: String? = nil
    var backend:AICompatibleBackend? = nil
    var runtimeCapacity:AIServerCapacity? = nil
    var validatedCompatibleIdentity:String? = nil
    var compatibleSettingsIdentity:String { [baseURL ?? "",compatibleBackend.rawValue,String(contextLimit ?? 8192),credentialRevision?.uuidString ?? ""].joined(separator:"|") }
    var compatibleTestReady:Bool {provider == .openAICompatible && validatedCompatibleIdentity == compatibleSettingsIdentity && !modelID.isEmpty && models.contains{$0.id==modelID}}
    var compatibleBackend:AICompatibleBackend {backend ?? .automatic}
    func hasFreshRuntimeCapacity(now:Date=Date())->Bool {
        guard provider == .openAICompatible,compatibleBackend.probesLMStudio,let value=runtimeCapacity,value.endpoint==baseURL,value.modelID==modelID,value.selection==compatibleBackend else{return false}
        return (0...60).contains(now.timeIntervalSince(value.observedAt))
    }
    func effectiveCapacity(now:Date=Date())->AIEffectiveCapacity {
        if hasFreshRuntimeCapacity(now:now),let value=runtimeCapacity,let context=value.context{return .init(context:context,outputLimit:value.outputLimit,source:NSLocalizedString("IrodoriL10n_Loaded_capacity_reported_by_LM_Studio", value: "Loaded capacity reported by LM Studio", comment: "Irodori and AI interface"))}
        if provider == .privateCloudCompute{return .init(context:32768,source:NSLocalizedString("IrodoriL10n_Apple_PCC_32_768_SDK_default_capacity", value: "Apple PCC (32,768; SDK default capacity)", comment: "Irodori and AI interface"))}
        if let context=contextLimit{return .init(context:context,source:NSLocalizedString("IrodoriL10n_Manual_fallback", value: "Manual fallback", comment: "Irodori and AI interface"))}
        return provider == .chatGPT ? .init(context:65536,source:NSLocalizedString("IrodoriL10n_ChatGPT_fallback_65_536_capacity_not_retrieved_not_a_guaranteed_limi", value: "ChatGPT fallback (65,536; capacity not retrieved, not a guaranteed limit)", comment: "Irodori and AI interface")) : .init(context:8192,source:NSLocalizedString("IrodoriL10n_Default_8_192", value: "Default (8,192)", comment: "Irodori and AI interface"))
    }
    var inferenceTimeoutMinutes: Double? = nil
    var inferenceTimeoutSeconds: TimeInterval { (inferenceTimeoutMinutes ?? 3) * 60 }
    static func validatedTimeoutMinutes(_ text:String)throws->Double {
        guard let value=Double(text.trimmingCharacters(in:.whitespacesAndNewlines)),value.isFinite,value>0,(value*60).isFinite else{throw AIConnectionError.invalid_timeout}
        return value
    }
    var credentialRevision: UUID? = nil
    var clientID: String?
    var subject: String?
    var isUnregisteredChatGPT: Bool { provider == .chatGPT && clientID == nil && subject == nil }
    var status: AIConnectionStatus = .disconnected
    var models: [AIConnectionModel] = []
    var modelID: String = ""
    var effort: String?
    mutating func selectModel(_ id: String) {
        modelID = models.contains(where:{$0.id==id}) ? id : ""
        runtimeCapacity=nil
        effort = nil // No unsupported preference survives a model change.
    }
    mutating func updateModels(_ value:[AIConnectionModel]) {
        models=value
        guard let selected=value.first(where:{$0.id==modelID}) else {let defaults=value.filter{$0.isDefault==true};modelID=defaults.count==1 ? defaults[0].id : "";effort=nil;return}
        if let effort, !selected.efforts.contains(effort) {self.effort=nil}
    }
}
struct AIConnectionTokens: Codable, Equatable {
    var clientID: String
    var subject: String?
    var access: String
    var refresh: String
    var idToken: String
    var expiry: Date
    var scopes: [String]
    // Persist a rotation BEFORE JWKS verification, so a transient outage cannot lose a single-use refresh.
    var pendingVerificationAt: Date?
}
protocol AIConnectionSecretStorage {
    func read(_ key:String) throws -> Data?
    func write(_ value:Data?, key:String) throws
}
struct AIConnectionKeychain: AIConnectionSecretStorage {
    private let service = "com.limuraproducts.novelspeaker.ai-connection.v1"
    private func query(_ key:String) -> [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,
         kSecAttrAccount as String:key,kSecAttrSynchronizable as String:false]
    }
    func read(_ key:String) throws -> Data? {
        var q=query(key);q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        var value:CFTypeRef?;let status=SecItemCopyMatching(q as CFDictionary,&value)
        if status==errSecItemNotFound {return nil}
        guard status==errSecSuccess,let data=value as? Data else {throw AIConnectionError.storage_failed};return data
    }
    func write(_ value:Data?,key:String) throws {
        let q=query(key)
        guard let value else {let status=SecItemDelete(q as CFDictionary);guard status==errSecSuccess || status==errSecItemNotFound else{throw AIConnectionError.storage_failed};return}
        let attrs:[String:Any]=[kSecValueData as String:value,kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status=SecItemUpdate(q as CFDictionary,attrs as CFDictionary)
        if status==errSecItemNotFound {var item=q;attrs.forEach{item[$0.key]=$0.value};guard SecItemAdd(item as CFDictionary,nil)==errSecSuccess else{throw AIConnectionError.storage_failed}}
        else if status != errSecSuccess {throw AIConnectionError.storage_failed}
    }
}
// Used only by isolated tests; never populated from existing Keychain or application data.
final class AIMemorySecrets: AIConnectionSecretStorage {
    var values:[String:Data]=[:]
    func read(_ key:String) throws -> Data? {values[key]}
    func write(_ value:Data?,key:String) throws {values[key]=value}
}
@MainActor final class AIConnectionStore: ObservableObject {
    @Published private(set) var records:[AIConnectionRecord]=[]
    @Published private(set) var loadFailed=false
    @Published private(set) var timeoutSaveNotice:String?
    @Published private(set) var capacitySaveNotice:String?
    @Published private(set) var connectionSaveNotice:String?
    var saveNotices: [String] { [timeoutSaveNotice, capacitySaveNotice, connectionSaveNotice].compactMap { $0 } }
    func takeSaveNotices() -> [String] {
        let notices = saveNotices
        guard !notices.isEmpty else { return [] }
        timeoutSaveNotice=nil; capacitySaveNotice=nil; connectionSaveNotice=nil
        return notices
    }
    private let secrets: AIConnectionSecretStorage
    private let file:URL?
    init(file:URL?,secrets:AIConnectionSecretStorage) {
        self.file=file;self.secrets=secrets
        do {
            if let file,FileManager.default.fileExists(atPath:file.path) {
                let data=try Data(contentsOf:file)
                guard data.count<=2_000_000 else{throw AIConnectionError.storage_failed}
                records=try JSONDecoder().decode([AIConnectionRecord].self,from:data)
                guard records.count<=100,Set(records.map(\.id)).count==records.count else{throw AIConnectionError.storage_failed}
            }
        } catch {loadFailed=true;records=[]}
    }
    static func local() -> AIConnectionStore {
        let base=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
        return .init(file:base.appendingPathComponent("AIConnections/connections-v1.json"),secrets:AIConnectionKeychain())
    }
    private func persist(_ value:[AIConnectionRecord]) throws {
        guard !loadFailed else{throw AIConnectionError.storage_failed}
        if let file {
            let parent=file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true)
            var folder=parent;var flags=URLResourceValues();flags.isExcludedFromBackup=true;try folder.setResourceValues(flags)
            try JSONEncoder().encode(value).write(to:file,options:[.atomic,.completeFileProtection])
            var target=file;try target.setResourceValues(flags)
        }
        records=value
    }
    static func validClient(_ id:String)->Bool {id != "dynamic_agent_client" && id.range(of:"^[A-Za-z0-9_-]{1,200}$",options:.regularExpression) != nil}
    func add(name:String,clientID:String?,automaticallyNamed:Bool=false) throws -> UUID {
        let name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,name.count<=100,records.count<100 else{throw AIConnectionError.invalid_name}
        let clientID=clientID?.trimmingCharacters(in:.whitespacesAndNewlines)
        if let clientID {guard Self.validClient(clientID), !records.contains(where:{$0.clientID==clientID}) else{throw AIConnectionError.invalid_client}}
        var row=AIConnectionRecord(name:name);row.clientID=clientID;row.automaticallyNamed=automaticallyNamed
        try persist(records+[row]);return row.id
    }
    static var compatibleDefaultName:String {
        NSLocalizedString("AICompatible_DefaultName",value:"Compatible API connection",comment:"")
    }
    var suggestedCompatibleName:String {uniqueName(Self.compatibleDefaultName,excluding:nil)}
    func addCompatible(name:String?=nil,baseURL:String,key:String,context:Int?=nil,backend:AICompatibleBackend = .automatic,allowLocalHTTPKey:Bool=false)throws->UUID {
        let name=(name ?? Self.compatibleDefaultName).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !name.isEmpty,name.count<=100,records.count<100 else{throw AIConnectionError.invalid_name}
        let url=try AICompatibleEndpoint.normalized(baseURL)
        let consent=allowLocalHTTPKey ? AICompatibleEndpoint.localHTTPKeyConsentTarget(url) : nil
        guard context==nil || (512...262144).contains(context!),key.utf8.count<=10000 else{throw AIAnalysisError.invalidEndpoint}
        guard key.isEmpty || AICompatibleEndpoint.keyPermitted(url,consentURL:consent) else{throw AIAnalysisError.localHTTPKeyNotAllowed}
        var row=AIConnectionRecord(name:uniqueName(name,excluding:nil))
        row.provider = .openAICompatible;row.baseURL=url.absoluteString;row.contextLimit=context;row.backend=backend;row.localHTTPKeyConsentURL=consent;row.credentialRevision=UUID()
        try secrets.write(key.isEmpty ? nil : Data(key.utf8),key:"api-key-"+row.id.uuidString)
        do{try persist(records+[row])}catch{try? secrets.write(nil,key:"api-key-"+row.id.uuidString);throw error}
        return row.id
    }
    func updateCompatible(_ id:UUID,baseURL:String,key:String?,context:Int?,backend:AICompatibleBackend?=nil,allowLocalHTTPKey:Bool?=nil)throws {
        let url=try AICompatibleEndpoint.normalized(baseURL)
        guard context==nil || (512...262144).contains(context!),key?.utf8.count ?? 0 <= 10000 else{throw AIAnalysisError.invalidEndpoint}
        var row=try record(id);guard row.provider == .openAICompatible else{throw AIAnalysisError.invalidEndpoint}
        let endpointChanged=row.baseURL != url.absoluteString
        let target=AICompatibleEndpoint.localHTTPKeyConsentTarget(url)
        let consent=(allowLocalHTTPKey ?? (!endpointChanged && row.localHTTPKeyConsentURL==target)) ? target : nil
        guard key?.isEmpty != false || AICompatibleEndpoint.keyPermitted(url,consentURL:consent) else{throw AIAnalysisError.localHTTPKeyNotAllowed}
        let permissionChanged=row.localHTTPKeyConsentURL != consent
        row.localHTTPKeyConsentURL=consent
        let protocolChanged=backend.map { ($0 == .claudeMessages) != (row.compatibleBackend == .claudeMessages) } ?? false
        if endpointChanged || protocolChanged {row.models=[];row.modelID="";row.effort=nil;row.status = .disconnected}
        row.baseURL=url.absoluteString;row.contextLimit=context;if let backend{row.backend=backend}
        // Never forward a saved secret to a changed endpoint merely because its editor was left blank.
        let replacement=key ?? (endpointChanged ? "" : nil)
        if replacement != nil || permissionChanged {row.credentialRevision=UUID()}
        // Clear the previous endpoint's secret before publishing the new URL, even if
        // Keychain subsequently rejects the new credential.
        if endpointChanged {try secrets.write(nil,key:"api-key-"+id.uuidString)}
        // Metadata revision is committed first: even if a subsequent Keychain write fails,
        // previously previewed results cannot silently apply under a changed credential.
        try update(row)
        if let replacement, !endpointChanged || !replacement.isEmpty {try secrets.write(replacement.isEmpty ? nil : Data(replacement.utf8),key:"api-key-"+id.uuidString)}
    }
    func apiKey(_ id:UUID)throws->String? {
        guard let data=try secrets.read("api-key-"+id.uuidString) else{return nil}
        guard let text=String(data:data,encoding:.utf8) else{throw AIConnectionError.storage_failed};return text
    }
    // Local settings only: no model construction, entitlement mutation or network.
    var hasPrivateCloudCompute:Bool {records.contains{$0.provider == .privateCloudCompute}}
    // Idempotent, even when invoked outside the disabled settings button.
    func addPrivateCloudCompute() throws -> UUID {
        if let existing=records.first(where:{$0.provider == .privateCloudCompute}) {return existing.id}
        guard records.count<100 else{throw AIConnectionError.invalid_name}
        var row=AIConnectionRecord(name:uniqueName("Apple Private Cloud Compute",excluding:nil))
        row.provider = .privateCloudCompute
        row.models=[.init(id:"apple-pcc",name:"Apple Private Cloud Compute",efforts:[])]
        row.modelID="apple-pcc";row.status = .connected
        try persist(records+[row]);return row.id
    }
    func removePrivateCloudCompute(_ id:UUID)throws {
        guard try record(id).provider == .privateCloudCompute else{throw AIConnectionError.invalid_client}
        // PCC has no saved credentials. Other providers and their secrets are untouched.
        try persist(records.filter{$0.id != id})
    }
    func removeCompatible(_ id:UUID)throws {
        guard try record(id).provider == .openAICompatible else{throw AIConnectionError.invalid_client}
        let key="api-key-"+id.uuidString
        let previous=try secrets.read(key)
        try secrets.write(nil,key:key)
        do {try persist(records.filter{$0.id != id})}
        catch {
            if let previous {try? secrets.write(previous,key:key)}
            throw error
        }
    }
    func removeUnregisteredChatGPT(_ id: UUID) throws {
        // Recheck the stored row: registration may have started since the UI offered deletion.
        guard try record(id).isUnregisteredChatGPT, try tokens(id) == nil else {
            throw AIConnectionError.invalid_client
        }
        try persist(records.filter { $0.id != id })
    }
    func addChatGPT() throws -> UUID {
        try add(name:uniqueName("ChatGPT",excluding:nil),clientID:nil,automaticallyNamed:true)
    }
    private func uniqueName(_ base:String,excluding id:UUID?) -> String {
        let used=Set(records.filter{$0.id != id}.map(\.name))
        if !used.contains(base) {return base}
        var n=2
        while used.contains(base+"("+String(n)+")") {n+=1}
        return base+"("+String(n)+")"
    }
    func applyInitialAccountName(_ verifiedName:String?,to row:inout AIConnectionRecord) {
        guard row.automaticallyNamed==true,row.automaticAccountNameApplied != true else{return}
        let cleaned=verifiedName?.components(separatedBy:.controlCharacters).joined(separator:" ").trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        let base=cleaned.isEmpty ? "ChatGPT" : String(cleaned.prefix(80))+NSLocalizedString("IrodoriL10n_s_ChatGPT", value: "'s ChatGPT", comment: "Irodori and AI interface")
        row.name=uniqueName(base,excluding:row.id)
        row.automaticAccountNameApplied=true
    }
    func rename(_ id:UUID,to name:String)throws {
        var row=try record(id);row.name=name.trimmingCharacters(in:.whitespacesAndNewlines)
        row.automaticallyNamed=false;try update(row)
    }
    func record(_ id:UUID)throws->AIConnectionRecord {guard let r=records.first(where:{$0.id==id}) else{throw AIConnectionError.cancelled};return r}
    func update(_ row:AIConnectionRecord)throws {
        guard row.inferenceTimeoutSeconds.isFinite,row.inferenceTimeoutSeconds>0 else{throw AIConnectionError.invalid_timeout}
        guard let n=records.firstIndex(where:{$0.id==row.id}),!row.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,row.name.count<=100 else{throw AIConnectionError.invalid_name}
        if let client=row.clientID {guard Self.validClient(client),!records.contains(where:{$0.id != row.id && $0.clientID==client}) else{throw AIConnectionError.invalid_client}}
        if row.provider == .privateCloudCompute,records[n].provider != .privateCloudCompute,records.contains(where:{$0.id != row.id && $0.provider == .privateCloudCompute}) {throw AIPCCRegistrationError.duplicate}
        var updated=row
        if records[n].compatibleSettingsIdentity != row.compatibleSettingsIdentity {updated.validatedCompatibleIdentity=nil}
        if records[n].baseURL != row.baseURL || records[n].modelID != row.modelID || records[n].compatibleBackend != row.compatibleBackend{updated.runtimeCapacity=nil}
        var copy=records;copy[n]=updated;try persist(copy)
    }
    func saveNameDraft(_ text:String,id:UUID) {
        do {
            if try record(id).name != text.trimmingCharacters(in:.whitespacesAndNewlines){try rename(id,to:text)}
            connectionSaveNotice=nil
        } catch {connectionSaveNotice=NSLocalizedString("IrodoriL10n_Connection_name_was_not_saved_Enter_1_100_characters_The_previous_na", value: "Connection name was not saved. Enter 1–100 characters. The previous name was kept.", comment: "Irodori and AI interface")}
    }
    func reportDetailSaveFailure(){connectionSaveNotice=NSLocalizedString("IrodoriL10n_Could_not_save_the_URL_API_key_or_context_settings_Previous_settings", value: "Could not save the URL, API key, or context settings. Previous settings were kept. Check your input.", comment: "Irodori and AI interface")}
    func saveContextFallbackDraft(_ text:String,id:UUID) {
        let raw=text.trimmingCharacters(in:.whitespacesAndNewlines),value=Int(text.trimmingCharacters(in:.whitespacesAndNewlines))
        guard raw.isEmpty || (value != nil && (512...262144).contains(value!)) else{capacitySaveNotice=NSLocalizedString("IrodoriL10n_Fallback_context_was_not_saved_Leave_empty_or_specify_512_262144_Pre", value: "Fallback context was not saved. Leave empty or specify 512–262144. Previous settings were kept.", comment: "Irodori and AI interface");return}
        do{var row=try record(id);if row.contextLimit != value{row.contextLimit=value;try update(row)};capacitySaveNotice=nil}
        catch{capacitySaveNotice=NSLocalizedString("IrodoriL10n_Could_not_save_fallback_context_Previous_settings_were_kept", value: "Could not save fallback context. Previous settings were kept.", comment: "Irodori and AI interface")}
    }
    func saveInferenceTimeoutDraft(_ text:String,id:UUID) {
        let value:Double
        do{value=try AIConnectionRecord.validatedTimeoutMinutes(text)}
        catch{timeoutSaveNotice=NSLocalizedString("IrodoriL10n_Invalid_wait_time_not_saved_Enter_a_finite_number_of_minutes_greater", value: "Invalid wait time; not saved. Enter a finite number of minutes greater than zero. The previous value was kept.", comment: "Irodori and AI interface");return}
        do {
            var row=try record(id)
            if value != (row.inferenceTimeoutMinutes ?? 3) {row.inferenceTimeoutMinutes=value;try update(row)}
            timeoutSaveNotice=nil
        }catch{timeoutSaveNotice=NSLocalizedString("IrodoriL10n_Could_not_save_wait_time_The_previous_value_was_kept", value: "Could not save wait time. The previous value was kept.", comment: "Irodori and AI interface")}
    }
    func hostID()throws->String {
        if let data=try secrets.read("host"),let value=String(data:data,encoding:.utf8),value.hasPrefix("urn:uuid:"),UUID(uuidString:String(value.dropFirst(9))) != nil {return value}
        // A corrupt existing identity must not silently create another host.
        guard try secrets.read("host")==nil else{throw AIConnectionError.storage_failed}
        let id="urn:uuid:"+UUID().uuidString.lowercased();try secrets.write(Data(id.utf8),key:"host");return id
    }
    func tokens(_ id:UUID)throws->AIConnectionTokens? {
        guard let data=try secrets.read("tokens-"+id.uuidString) else{return nil}
        return try JSONDecoder().decode(AIConnectionTokens.self,from:data)
    }
    func saveTokens(_ value:AIConnectionTokens?,id:UUID)throws {try secrets.write(try value.map{try JSONEncoder().encode($0)},key:"tokens-"+id.uuidString)}
    func signOutLocally(_ id:UUID)throws {try saveTokens(nil,id:id);var r=try record(id);r.status = .disconnected;try update(r)}
}


extension AIConnectionRecord {
    var analysisIdentity:String {
        // No credentials in the comparison key. A token rotation does not change the selected analysis destination.
        [id.uuidString,provider.rawValue,clientID ?? "",subject ?? "",baseURL ?? "",modelID,effort ?? "",String(contextLimit ?? 8192),compatibleBackend.rawValue,credentialRevision?.uuidString ?? ""].joined(separator:"|")
    }
}


enum AIPCCRegistrationError:Error,LocalizedError {
    case duplicate
    var errorDescription:String? {NSLocalizedString("IrodoriL10n_An_Apple_Private_Cloud_Compute_connection_is_already_registered", value: "An Apple Private Cloud Compute connection is already registered.", comment: "Irodori and AI interface")}
}
