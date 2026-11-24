// Reused from the separately tested OAuth/SSE v2 connection probe. No credentials or live calls.
import Foundation
import CryptoKit
import Security

enum AIConnectionError: String, Error {
    case invalid_timeout
    case storage_failed, invalid_name, invalid_client, registration_required, account_mismatch, busy, reauthentication_required,
        random_failed, invalid_callback, invalid_state, access_denied, registration_incomplete
    case invalid_discovery, invalid_id_token, invalid_token_response, sharing_not_granted
    case invalid_catalog, unexpected_http, incomplete_stream, response_too_large, cancelled
    case sse_invalid_json, sse_invalid_utf8, sse_invalid_content_type, sse_missing_completed
    case sse_empty_output, sse_server_error, sse_server_failed, sse_server_incomplete, sse_completed_status_invalid
}

enum AISafeError {
    static func code(_ e:Error)->String {
        if let p=e as? AIConnectionError{return p.rawValue}
        if e is CancellationError{return "cancelled"}
        let n=e as NSError
        let domains=[NSURLErrorDomain:"nsurl",NSCocoaErrorDomain:"cocoa",NSPOSIXErrorDomain:"posix","kCFErrorDomainCFNetwork":"cfnetwork"]
        return (domains[n.domain] ?? "other_domain")+"_code_\(n.code)"
    }
}
enum AISSEHTTP {
    static func mime(_ value:String?)->String {
        guard let value else{return "absent"}
        return value.split(separator:";").first?.trimmingCharacters(in:.whitespaces).lowercased()=="text/event-stream" ? "event_stream" : "other"
    }
    static func validate(status:Int,contentType:String?) throws {
        guard status==200 else{throw AIConnectionError.unexpected_http}
        guard mime(contentType) != "other" else{throw AIConnectionError.sse_invalid_content_type}
    }
}
final class AIChatGPTNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {completionHandler(nil)}
}

struct AISSE {
    private var lines=[String]()
    private(set) var text=""
    private(set) var refusalText=""
    private(set) var completed=false
    private(set) var model:String?
    private(set) var failureCode:String?
    private(set) var frameCount=0
    private(set) var lastEventKind="none"
    mutating func push(_ line:String) throws {
        if line.isEmpty {try consume()}
        else if line.hasPrefix("data:") {
            lines.append(String(line.dropFirst(5)).trimmingCharacters(in:.whitespaces))
            guard lines.joined().utf8.count<=1_000_000 else{throw AIConnectionError.response_too_large}
        }
    }
    private mutating func consume() throws {
        guard !lines.isEmpty else{return};defer{lines=[]}
        let body=lines.joined(separator:"\n");frameCount+=1
        if body=="[DONE]"{lastEventKind="done_marker";return}
        let e:[String:Any]
        do{e=try AIChatGPTCore.json(Data(body.utf8))}catch{throw AIConnectionError.sse_invalid_json}
        let type=e["type"] as? String
        let allowed=["response.created","response.in_progress","response.output_item.added","response.output_item.done","response.content_part.added","response.content_part.done","response.output_text.delta","response.output_text.done","response.completed","response.failed","response.incomplete","error"]
        lastEventKind=allowed.contains(type ?? "") ? type! : "other"
        if let response=e["response"] as? [String:Any],let value=response["model"] as? String {
            guard value.count<=200,model==nil || model==value else{throw AIConnectionError.sse_invalid_json};model=value
        }
        if let response=e["response"] as? [String:Any],let error=response["error"] as? [String:Any]{failureCode=error["code"] as? String}
        if let response=e["response"] as? [String:Any],let details=response["incomplete_details"] as? [String:Any]{failureCode=details["reason"] as? String}
        if type=="response.output_text.delta",let delta=e["delta"] as? String{text+=delta}
        if type=="response.refusal.delta",let delta=e["delta"] as? String{refusalText+=delta}
        if type=="response.refusal.done",let refusal=e["refusal"] as? String{refusalText=refusal}
        guard refusalText.utf8.count<=16384 else{throw AIConnectionError.response_too_large}
        if type=="response.completed" {
            guard (e["response"] as? [String:Any])?["status"] as? String=="completed" else{throw AIConnectionError.sse_completed_status_invalid}
            completed=true
        }
        if type=="error"{throw AIConnectionError.sse_server_error}
        if type=="response.failed"{throw AIConnectionError.sse_server_failed}
        if type=="response.incomplete"{throw AIConnectionError.sse_server_incomplete}
        if text.utf8.count>16384{throw AIConnectionError.response_too_large}
    }
    mutating func finish() throws -> String {
        try consume()
        guard completed else{throw AIConnectionError.sse_missing_completed}
        guard refusalText.isEmpty else{throw AIAnalysisError.refusal}
        guard !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{throw AIConnectionError.sse_empty_output}
        return text
    }
}

// AsyncBytes.lines omits empty lines on the tested Foundation runtime. Decode raw
// bytes so LF, CRLF and CR frame separators survive, including split UTF-8 chunks.
struct AISSEBytes {
    private var line=Data()
    private var afterCR=false
    private var firstLine=true
    private var stream=AISSE()
    private(set) var byteCount=0
    private(set) var lineCount=0
    var completed:Bool{stream.completed}
    var model:String?{stream.model}
    var outputText:String{stream.text}
    var refusalText:String{stream.refusalText}
    var failureCode:String?{stream.failureCode}
    var frameCount:Int{stream.frameCount}
    var lastEventKind:String{stream.lastEventKind}
    mutating func push(_ byte:UInt8) throws {
        byteCount+=1
        if afterCR {afterCR=false;if byte==10{return}}
        if byte==13 {try endLine();afterCR=true}
        else if byte==10 {try endLine()}
        else {line.append(byte);if line.count>1_000_000{throw AIConnectionError.response_too_large}}
    }
    private mutating func endLine() throws {
        guard var value=String(data:line,encoding:.utf8) else{throw AIConnectionError.sse_invalid_utf8}
        line.removeAll(keepingCapacity:true);lineCount+=1
        if firstLine {firstLine=false;if value.first=="\u{FEFF}"{value.removeFirst()}}
        try stream.push(value)
    }
    mutating func finish() throws -> String {
        if !line.isEmpty{try endLine()}
        return try stream.finish()
    }
}

struct AIChatGPTIdentity: Equatable {
    let subject: String
    let name: String?
}

enum AIChatGPTCore {
    enum Callback { case authorized(code:String,clientID:String); case denied }
    static let issuer = "https://auth.openai.com"
    static let resource = "https://api.openai.com/v1"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static func b64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ text: String) throws -> Data {
        guard text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
              let data = Data(base64Encoded: text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4-text.count%4)%4)) else { throw AIConnectionError.invalid_id_token }
        return data
    }
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AIConnectionError.random_failed }
        return b64(Data(bytes))
    }
    static func challenge(_ verifier: String) -> String { b64(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    static func equal(_ a: String, _ b: String) -> Bool {
        let x=Array(a.utf8), y=Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x,y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    static func json(_ data: Data) throws -> [String: Any] {
        guard data.count <= 2_000_000, let d=try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AIConnectionError.invalid_token_response }
        return d
    }
    static func form(_ values: [String:String]) -> Data {
        let allowed=CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return Data(values.sorted(by: {$0.key<$1.key}).map { $0.key.addingPercentEncoding(withAllowedCharacters: allowed)! + "=" + $0.value.addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "&").utf8)
    }
    static func parseCallback(_ items:[URLQueryItem],expectedState:String, savedClientID:String? = nil) throws -> Callback {
        func one(_ name:String)->String? {let a=items.filter{$0.name==name};return a.count==1 ? a[0].value : nil}
        guard let state=one("state"),equal(state,expectedState) else{throw AIConnectionError.invalid_state}
        if items.contains(where:{$0.name=="error"}) {
            guard let error=one("error"),!error.isEmpty else{throw AIConnectionError.invalid_callback};return .denied
        }
        guard let code=one("code"),!code.isEmpty,code.count<=8192,
              let client=one("client_id") ?? savedClientID,client != "dynamic_agent_client",
              items.filter({$0.name == "client_id"}).count <= 1,
              savedClientID == nil || client == savedClientID,
              client.range(of:"^[A-Za-z0-9_-]{1,200}$",options:.regularExpression) != nil else{throw AIConnectionError.registration_incomplete}
        return .authorized(code:code,clientID:client)
    }
    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        var length=body.count, encoded=[UInt8]()
        if length < 128 { encoded=[UInt8(length)] }
        else { while length>0 { encoded.insert(UInt8(length&255),at:0);length >>= 8 }; encoded.insert(0x80|UInt8(encoded.count),at:0) }
        return Data([tag]+encoded)+body
    }
    private static func integer(_ value: Data) -> Data {
        var bytes=Array(value);while bytes.count>1 && bytes[0]==0 { bytes.removeFirst() }
        if bytes.first.map({$0&0x80 != 0}) == true { bytes.insert(0,at:0) }
        return der(2,Data(bytes))
    }
    // RS256 verification using Apple's public Security framework. No unsigned decoding fallback.
    @discardableResult
    static func verify(_ token: String, jwks: [String:Any], clientID: String, nonce: String?, now: TimeInterval = Date().timeIntervalSince1970) throws -> AIChatGPTIdentity {
        let parts=token.split(separator: ".",omittingEmptySubsequences:false).map(String.init)
        guard parts.count==3 else { throw AIConnectionError.invalid_id_token }
        let h=try json(decode(parts[0])), p=try json(decode(parts[1]))
        guard h["alg"] as? String == "RS256", let kid=h["kid"] as? String,
              h["crit"] == nil, h["b64"] == nil,
              let keys=jwks["keys"] as? [[String:Any]] else { throw AIConnectionError.invalid_id_token }
        let matches=keys.filter { $0["kid"] as? String == kid }
        guard matches.count==1 else { throw AIConnectionError.invalid_id_token }
        let k=matches[0]
        guard k["kty"] as? String == "RSA", k["use"] == nil || k["use"] as? String == "sig",
              k["alg"] == nil || k["alg"] as? String == "RS256",
              k["key_ops"] == nil || (k["key_ops"] as? [String])?.contains("verify") == true,
              let nText=k["n"] as? String, let eText=k["e"] as? String else { throw AIConnectionError.invalid_id_token }
        let n=try decode(nText), e=try decode(eText)
        guard n.count>=256, n.count<=1024, !e.isEmpty, e.count<=8 else { throw AIConnectionError.invalid_id_token }
        let keyData=der(0x30,integer(n)+integer(e))
        let attrs:[CFString:Any]=[kSecAttrKeyType:kSecAttrKeyTypeRSA,kSecAttrKeyClass:kSecAttrKeyClassPublic]
        guard let key=SecKeyCreateWithData(keyData as CFData,attrs as CFDictionary,nil),
              SecKeyVerifySignature(key,.rsaSignatureMessagePKCS1v15SHA256,Data((parts[0]+"."+parts[1]).utf8) as CFData,try decode(parts[2]) as CFData,nil) else { throw AIConnectionError.invalid_id_token }
        let audiences=(p["aud"] as? [String]) ?? (p["aud"] as? String).map {[$0]} ?? []
        guard p["iss"] as? String == issuer, audiences.contains(clientID),
              (audiences.count<=1 || p["azp"] as? String==clientID),
              (p["azp"] == nil || p["azp"] as? String==clientID),
              let exp=p["exp"] as? Double, exp>now-5,
              let iat=p["iat"] as? Double, iat<=now+5,
              let sub=p["sub"] as? String, !sub.isEmpty,
              (nonce == nil || (p["nonce"] as? String).map { equal($0,nonce!) } == true),
              p["nbf"] == nil || (p["nbf"] as? Double).map({$0<=now+5}) == true else { throw AIConnectionError.invalid_id_token }
        // Profile claims are exposed ONLY after the signature and all identity checks above.
        return AIChatGPTIdentity(subject:sub,name:p["name"] as? String)
    }
}
