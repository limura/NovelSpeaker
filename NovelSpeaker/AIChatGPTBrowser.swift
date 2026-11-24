import UIKit
import AuthenticationServices
import Network

// Reuses the probe's loopback + explicit ASWeb dismissal, not callbackURLScheme=http.
@MainActor final class AIChatGPTBrowser: NSObject, AIConnectionBrowser, ASWebAuthenticationPresentationContextProviding {
    private var listener:NWListener?
    private var clients:[NWConnection]=[]
    private var browser:ASWebAuthenticationSession?
    private var completion:CheckedContinuation<[URLQueryItem],Error>?
    private var deadline:Task<Void,Never>?
    private var attempt=UUID()
    private var callback:URL?
    private var expectedState:String?
    private weak var anchor:UIWindow?
    init(anchor:UIWindow? = nil){self.anchor=anchor}
    func authorize(makeURL:@escaping(URL)throws->URL)async throws->[URLQueryItem] {
        guard completion==nil else{throw AIConnectionError.busy}
        let cancellationTicket=UUID();attempt=cancellationTicket
        return try await withTaskCancellationHandler(operation:{
            try await withCheckedThrowingContinuation { continuation in
                self.completion=continuation;let ticket=self.attempt
                do {
                    let parameters=NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
                    let l=try NWListener(using:parameters);self.listener=l
                    l.stateUpdateHandler={ [weak self,weak l] status in Task { @MainActor in
                        guard let self,let l,self.attempt==ticket else{return}
                        switch status {
                        case .ready:
                            guard let port=l.port else{self.complete(.failure(AIConnectionError.invalid_callback));return}
                            let callback=URL(string:"http://127.0.0.1:\(port.rawValue)/auth/callback")!
                            self.callback=callback
                            do {
                                let url=try makeURL(callback)
                                self.expectedState=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name=="state"})?.value
                                let session=ASWebAuthenticationSession(url:url,callbackURLScheme:nil){[weak self] _,_ in Task { @MainActor in
                                    guard let self,self.attempt==ticket else{return};self.cancel()
                                }}
                                session.presentationContextProvider=self;session.prefersEphemeralWebBrowserSession=true;self.browser=session
                                guard session.start() else{throw AIConnectionError.invalid_callback}
                            } catch {self.complete(.failure(error))}
                        case .failed:self.complete(.failure(AIConnectionError.invalid_callback))
                        default:break
                        }
                    }}
                    l.newConnectionHandler={ [weak self] c in Task { @MainActor in
                        guard let self,self.attempt==ticket,self.clients.count<8 else{c.cancel();return}
                        self.clients.append(c);c.start(queue:.main);self.receive(c,previous:Data(),ticket:ticket)
                        Task { [weak self,weak c] in
                            try? await Task.sleep(nanoseconds:10_000_000_000)
                            guard let self,let c,self.attempt==ticket else{return};self.close(c)
                        }
                    }}
                    l.start(queue:.main)
                    self.deadline=Task { [weak self] in
                        do {try await Task.sleep(nanoseconds:300_000_000_000)}catch{return}
                        guard let self,self.attempt==ticket else{return};self.complete(.failure(URLError(.timedOut)))
                    }
                } catch {self.complete(.failure(error))}
            }
        },onCancel:{Task { @MainActor in if self.attempt==cancellationTicket {self.cancel()} }})
    }
    func cancel(){complete(.failure(CancellationError()))}
    private func complete(_ result:Result<[URLQueryItem],Error>) {
        guard let completion else{return};self.completion=nil;attempt=UUID()
        deadline?.cancel();deadline=nil;listener?.cancel();listener=nil
        clients.forEach{$0.cancel()};clients=[];callback=nil;expectedState=nil
        browser?.cancel();browser=nil;completion.resume(with:result)
    }
    private func close(_ c:NWConnection){c.cancel();clients.removeAll{$0===c}}
    private func receive(_ c:NWConnection,previous:Data,ticket:UUID) {
        c.receive(minimumIncompleteLength:1,maximumLength:4096){ [weak self] data,_,end,error in Task { @MainActor in
            guard let self,self.attempt==ticket else{c.cancel();return}
            var bytes=previous;if let data{bytes.append(data)}
            guard bytes.count<=32768,error==nil else{self.close(c);return}
            guard let request=String(data:bytes,encoding:.utf8),request.contains("\r\n\r\n") else {
                if end{self.close(c)}else{self.receive(c,previous:bytes,ticket:ticket)};return
            }
            guard let callback=self.callback else{self.close(c);return}
            let lines=request.components(separatedBy:"\r\n"),parts=lines[0].split(separator:" ")
            let hosts=lines.dropFirst().filter{$0.lowercased().hasPrefix("host:")}
            guard parts.count==3,parts[0]=="GET",!parts[1].hasPrefix("//"),hosts.count==1,
                  hosts[0].dropFirst(5).trimmingCharacters(in:.whitespaces)=="127.0.0.1:\(callback.port!)",
                  let u=URL(string:String(parts[1]),relativeTo:callback)?.absoluteURL,u.scheme=="http",u.host=="127.0.0.1",u.port==callback.port,u.path==callback.path else{self.close(c);return}
            let items=URLComponents(url:u,resolvingAgainstBaseURL:false)?.queryItems ?? []
            // Ignore unrelated requests; validate exact state again in the connection state machine.
            guard items.filter({$0.name=="state"}).count==1,let received=items.first(where:{$0.name=="state"})?.value,let expected=self.expectedState,AIChatGPTCore.equal(received,expected) else{self.close(c);return}
            let body=NSLocalizedString("IrodoriL10n_doctype_html_meta_charset_utf_8_title_NovelSpeaker_title_p_Please_re", value: "<!doctype html><meta charset=utf-8><title>NovelSpeaker</title><p>Please return to NovelSpeaker.</p>", comment: "Irodori and AI interface")
            let payload=Data(body.utf8)
            let headers="HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(payload.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; frame-ancestors 'none'; base-uri 'none'\r\nConnection: close\r\n\r\n"
            c.send(content:Data(headers.utf8)+payload,completion:.contentProcessed{[weak self] _ in Task { @MainActor in
                guard let self,self.attempt==ticket else{return};self.complete(.success(items))
            }})
        }}
    }
    func presentationAnchor(for session:ASWebAuthenticationSession)->ASPresentationAnchor {
        anchor ?? UIApplication.shared.connectedScenes.compactMap{$0 as? UIWindowScene}.flatMap(\.windows).first(where:{$0.isKeyWindow}) ?? ASPresentationAnchor()
    }
}
