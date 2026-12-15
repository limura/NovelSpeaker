import XCTest
@testable import NovelSpeaker

@MainActor final class AIConnectionTest:XCTestCase {
    final class HTTP:AIConnectionHTTP {
        var requests:[URLRequest]=[]
        var answer:((URLRequest)async throws->(Data,Int))!
        func send(_ r:URLRequest)async throws->(Data,Int){requests.append(r);return try await answer(r)}
    }
    final class Browser:AIConnectionBrowser {
        var count=0
        var lastURL:URL?
        var mode="reuse"
        var wait:CheckedContinuation<[URLQueryItem],Error>?
        func authorize(makeURL:@escaping(URL)throws->URL)async throws->[URLQueryItem] {
            count+=1
            let u=try makeURL(URL(string:"http://127.0.0.1:1234/auth/callback")!);lastURL=u
            let q=URLComponents(url:u,resolvingAgainstBaseURL:false)!.queryItems!
            if mode=="wait" {return try await withCheckedThrowingContinuation{wait=$0}}
            if mode=="cancel" {throw CancellationError()}
            let state=q.first{$0.name=="state"}!.value!
            var items=[URLQueryItem(name:"state",value:mode=="bad-state" ? "bad" : state),.init(name:"code",value:"synthetic")]
            if q.first(where:{$0.name=="client_id"})?.value=="dynamic_agent_client" {items.append(.init(name:"client_id",value:"oaiapp_fixture"))}
            if mode=="wrong-client"{items.append(.init(name:"client_id",value:"oaiapp_wrong"))}
            return items
        }
        func cancel(){wait?.resume(throwing:CancellationError());wait=nil}
    }
    var secrets:AIMemorySecrets!,store:AIConnectionStore!,http:HTTP!,browser:Browser!,connection:AIChatGPTConnection!,id:UUID!
    static let discovery:[String:Any] = ["issuer":"https://auth.openai.com","authorization_endpoint":"https://auth.openai.com/api/accounts/authorize","token_endpoint":"https://auth.openai.com/api/accounts/oauth/token","jwks_uri":"https://auth.openai.com/jwks","revocation_endpoint":"https://auth.openai.com/revoke"]
    func json(_ object:Any)throws->Data{try JSONSerialization.data(withJSONObject:object)}
    override func setUp()async throws {
        secrets=AIMemorySecrets();store=AIConnectionStore(file:nil,secrets:secrets);http=HTTP();browser=Browser()
        http.answer={r in
            if r.url!.path.contains("openid-configuration"){return(try self.json(Self.discovery),200)}
            if r.url!.path=="/jwks"{return(try self.json(["keys":[]]),200)}
            if r.url!.path.hasSuffix("/token"){return(try self.json(["access_token":"SYNTHETIC_ACCESS","refresh_token":"SYNTHETIC_REFRESH","id_token":"SYNTHETIC_ID","token_type":"Bearer","expires_in":3600,"scope":"chatgpt.tokens.use.direct offline_access"]),200)}
            if r.url!.path=="/revoke"{return(Data(),200)}
            return(try self.json(["models":[["slug":"model-a","display_name":"Model A","visibility":"list","supported_reasoning_levels":[["effort":"low"],["effort":"high"]]],["slug":"model-b","display_name":"Model B","visibility":"list"]]]),200)
        }
        connection=AIChatGPTConnection(store:store,http:http,browser:browser,verify:{_,_,_,_,_ in AIChatGPTIdentity(subject:"subject-fixture",name:nil)})
        id=try store.add(name:"テスト",clientID:"oaiapp_fixture")
    }
    func testReuseNeverDynamicAndSignOutRetainsIdentity()async throws {
        try await connection.connect(id)
        let q=URLComponents(url:try XCTUnwrap(browser.lastURL),resolvingAgainstBaseURL:false)!.queryItems!
        XCTAssertEqual(q.first{$0.name=="client_id"}?.value,"oaiapp_fixture");XCTAssertNil(q.first{$0.name=="agent_name_hint"})
        try await connection.signOut(id)
        XCTAssertNil(try store.tokens(id));XCTAssertEqual(try store.record(id).clientID,"oaiapp_fixture");XCTAssertEqual(try store.record(id).subject,"subject-fixture")
        try await connection.connect(id);XCTAssertEqual(browser.count,2)
    }
    func testMissingClientRequiresExplicitActionWithoutNetwork()async throws {
        let new=try store.add(name:"新規",clientID:nil)
        do{try await connection.connect(new);XCTFail()}catch{XCTAssertEqual(error as? AIConnectionError,.registration_required)}
        XCTAssertTrue(http.requests.isEmpty);XCTAssertEqual(browser.count,0)
    }
    func testExplicitNewRegistrationIsRetainedWhenExchangeFails()async throws {
        let local=AIConnectionStore(file:nil,secrets:AIMemorySecrets());let new=try local.add(name:"新規",clientID:nil)
        let c=AIChatGPTConnection(store:local,http:http,browser:browser)
        let previous=http.answer!
        http.answer={r in if r.url!.path.hasSuffix("/token"){return(Data(),500)};return try await previous(r)}
        do{try await c.connect(new,allowNewRegistration:true);XCTFail()}catch{}
        XCTAssertEqual(try local.record(new).clientID,"oaiapp_fixture");XCTAssertNil(try local.tokens(new))
        browser.mode="cancel";do{try await c.connect(new);XCTFail()}catch{}
        let query=URLComponents(url:try XCTUnwrap(browser.lastURL),resolvingAgainstBaseURL:false)!.queryItems!
        XCTAssertEqual(query.first{$0.name=="client_id"}?.value,"oaiapp_fixture")
    }
    func testWrongClientAndStateNeverExchange()async throws {
        for mode in ["bad-state","wrong-client","cancel"] {
            browser.mode=mode;http.requests=[]
            do{try await connection.connect(id);XCTFail()}catch{}
            XCTAssertFalse(http.requests.contains{$0.url!.path.hasSuffix("/token")});XCTAssertNil(try store.tokens(id));XCTAssertNil(connection.busyID)
        }
    }
    func testConcurrentAttemptAndCancelRejectStaleResult()async throws {
        browser.mode="wait"
        let task=Task{try await connection.connect(id)}
        while browser.wait==nil {await Task.yield()}
        do{try await connection.connect(id);XCTFail()}catch{XCTAssertEqual(error as? AIConnectionError,.busy)}
        connection.cancel();do{try await task.value;XCTFail()}catch{}
        XCTAssertNil(connection.busyID);XCTAssertNil(try store.tokens(id))
        browser.mode="reuse";try await connection.connect(id);XCTAssertEqual(try store.record(id).status,.connected)
    }
    func testAccountMismatchCannotReplaceCredentials()async throws {
        var r=try store.record(id);r.subject="other";try store.update(r)
        do{try await connection.connect(id);XCTFail()}catch{XCTAssertEqual(error as? AIConnectionError,.account_mismatch)}
        XCTAssertNil(try store.tokens(id));XCTAssertEqual(try store.record(id).subject,"other")
    }
    func testModelsOnlyAfterAuthCapabilitiesResetOnChange()async throws {
        do{try await connection.loadModels(id);XCTFail()}catch{}
        XCTAssertTrue(http.requests.isEmpty)
        try await connection.connect(id);try await connection.loadModels(id)
        var r=try store.record(id);XCTAssertEqual(r.models.count,2);XCTAssertEqual(r.models[0].efforts,["low","high"]);XCTAssertEqual(r.models[1].efforts,[])
        r.selectModel("model-a");r.effort="high";r.selectModel("model-b");XCTAssertNil(r.effort)
        r.selectModel("model-a");r.effort="high";r.updateModels([.init(id:"model-a",name:"A",efforts:["low"])]);XCTAssertNil(r.effort)
    }
    func testSIWCInferenceOmitsUnsupportedOutputLimitAndKeepsStreaming()async throws {
        try await connection.connect(id);try await connection.loadModels(id)
        var row=try store.record(id);row.selectModel("model-a");try store.update(row)
        http.answer={request in
            let body=try JSONSerialization.jsonObject(with:request.httpBody!) as! [String:Any]
            XCTAssertNil(body["max_output_tokens"]);XCTAssertNil(body["truncation"])
            XCTAssertEqual(body["stream"] as? Bool,true);XCTAssertEqual(body["store"] as? Bool,false)
            return(Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"model\":\"model-a\",\"status\":\"completed\"}}\n\n".utf8),200)
        }
        _ = try await connection.complete(id,prompt:.init(system:"synthetic",user:"{}",outputBudget:12345))
    }
    func testStreamingServerFailureReportsOnlyItsOwnSavedDiagnostic()async throws {
        try await connection.connect(id);try await connection.loadModels(id)
        var row=try store.record(id);row.selectModel("model-a");try store.update(row)
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:dir)}
        let log=AIResponseLogStore(file:dir.appendingPathComponent("records.json"),responseRecording:{_ in false})
        let unrelated=try XCTUnwrap(log.record(model:"model-a",reason:"unrelated",response:"",connectionID:id.uuidString))
        http.answer={_ in(Data("data: {\"type\":\"error\"}\n\n".utf8),200)}
        var recordedIDs:[String]=[]
        do {
            _ = try await connection.complete(id,prompt:.init(system:"synthetic",user:"{}",outputBudget:512),
                                              onDiagnostic:{recordedIDs.append($0)},diagnostics:log)
            XCTFail("Expected server stream error")
        } catch {
            XCTAssertEqual(error as? AIConnectionError,.sse_server_error)
        }
        let exact=try XCTUnwrap(recordedIDs.first)
        XCTAssertEqual(recordedIDs.count,1)
        XCTAssertNotEqual(exact,unrelated)
        let records=try log.load()
        XCTAssertEqual(records.count,2)
        let failure=AIAnalysisFailure.make(AIAnalysisFailureContext(underlying:AIConnectionError.sse_server_error,
                                                                   diagnosticLogID:exact),
                                           mode:.dialogue,connectionID:id.uuidString)
        XCTAssertEqual(failure.savedLog(in:records)?.reason,"sse_server_error")
    }

    func testExpiredCredentialsRefreshWithIssuedID()async throws {
        try await connection.connect(id);var t=try XCTUnwrap(store.tokens(id));t.expiry=Date.distantPast;try store.saveTokens(t,id:id)
        http.requests=[];try await connection.loadModels(id)
        let r=try XCTUnwrap(http.requests.first{$0.url!.path.hasSuffix("/token")})
        let body=String(data:try XCTUnwrap(r.httpBody),encoding:.utf8)!
        XCTAssertTrue(body.contains("grant_type=refresh_token"));XCTAssertTrue(body.contains("client_id=oaiapp_fixture"));XCTAssertFalse(body.contains("dynamic_agent_client"))
        XCTAssertNil(try store.tokens(id)?.pendingVerificationAt)
    }
    func testRotationCheckpointDoesNotRefreshTwiceAfterVerificationOutage()async throws {
        try await connection.connect(id);var t=try XCTUnwrap(store.tokens(id));t.expiry=Date.distantPast;try store.saveTokens(t,id:id)
        let previous=http.answer!;var unavailable=true
        http.answer={r in if r.url!.path=="/jwks",unavailable{return(Data(),503)};return try await previous(r)}
        do{try await connection.loadModels(id);XCTFail()}catch{}
        XCTAssertNotNil(try store.tokens(id)?.pendingVerificationAt)
        let before=http.requests.filter{$0.url!.path.hasSuffix("/token")}.count
        unavailable=false;try await connection.loadModels(id)
        XCTAssertEqual(http.requests.filter{$0.url!.path.hasSuffix("/token")}.count,before)
    }
    func testRevokedAuthNoAutoRegistration()async throws {
        try await connection.connect(id);var t=try XCTUnwrap(store.tokens(id));t.expiry=Date.distantPast;try store.saveTokens(t,id:id)
        let previous=http.answer!;http.answer={r in if r.url!.path.hasSuffix("/token"){return(try self.json(["error":"invalid_grant"]),400)};return try await previous(r)}
        do{try await connection.loadModels(id);XCTFail()}catch{}
        XCTAssertEqual(try store.record(id).status,.reauthenticationRequired);XCTAssertEqual(browser.count,1);XCTAssertEqual(try store.record(id).clientID,"oaiapp_fixture")
    }
    func testSignOutOfflineClearsTokensButKeepsRegistration()async throws {
        try await connection.connect(id);http.answer={_ in throw URLError(.notConnectedToInternet)}
        try await connection.signOut(id);XCTAssertNil(try store.tokens(id));XCTAssertEqual(try store.record(id).clientID,"oaiapp_fixture");XCTAssertTrue(connection.message!.contains("失効は確認できません"))
    }
    func testStoreSnapshotHasNoTokensAndHostIsStable()throws {
        let host=try store.hostID();XCTAssertEqual(try store.hostID(),host)
        let data=try JSONEncoder().encode(store.records);XCTAssertFalse(String(data:data,encoding:.utf8)!.contains("SYNTHETIC"))
        let again=AIConnectionStore(file:nil,secrets:secrets);XCTAssertEqual(try again.hostID(),host)
        XCTAssertThrowsError(try store.add(name:"",clientID:nil));XCTAssertThrowsError(try store.add(name:"duplicate",clientID:"oaiapp_fixture"))
    }
    func testDiscoveryRejectsExternalTokenEndpoint()throws {
        var d=Self.discovery;d["token_endpoint"]="https://other.invalid/token";XCTAssertThrowsError(try AIChatGPTDiscovery(json(d)))
    }
    func testReauthorizationMayOmitClientButCannotChangeIt()throws {
        let items=[URLQueryItem(name:"state",value:"s"),.init(name:"code",value:"c")]
        guard case .authorized(_,let id)=try AIChatGPTCore.parseCallback(items,expectedState:"s",savedClientID:"oaiapp_saved") else{return XCTFail()}
        XCTAssertEqual(id,"oaiapp_saved");XCTAssertThrowsError(try AIChatGPTCore.parseCallback(items,expectedState:"s"))
    }
    func testRawByteSSEPreservesBlankDelimitersAndUTF8()throws {
        let events="data: {\"type\":\"response.output_text.delta\",\"delta\":\"日本語\"}\r\n\r\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\r\n\r\n"
        var parser=AISSEBytes();for b in events.utf8{try parser.push(b)};XCTAssertEqual(try parser.finish(),"日本語")
        var incomplete=AISSEBytes();for b in "data: {\"type\":\"response.created\"}\n\n".utf8{try incomplete.push(b)};XCTAssertThrowsError(try incomplete.finish())
    }
    func testSeparateRegistrationsForSameAccountNeverShareTokens()async throws {
        try await connection.connect(id)
        let other=try store.add(name:"同じ人の別ワークスペース",clientID:"oaiapp_other_workspace")
        try await connection.connect(other)
        XCTAssertEqual(try store.record(id).subject,try store.record(other).subject)
        XCTAssertNotEqual(try store.tokens(id)?.clientID,try store.tokens(other)?.clientID)
        try await connection.signOut(id)
        XCTAssertNil(try store.tokens(id));XCTAssertNotNil(try store.tokens(other))
    }
    func testMetadataRoundTripExcludedFromBackupAndCorruptionDoesNotOverwrite()throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:folder)}
        let file=folder.appendingPathComponent("connections.json")
        let disk=AIConnectionStore(file:file,secrets:secrets)
        let new=try disk.add(name:"保存",clientID:"oaiapp_disk")
        XCTAssertEqual(try file.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup,true)
        let again=AIConnectionStore(file:file,secrets:secrets);XCTAssertEqual(try again.record(new).clientID,"oaiapp_disk")
        let broken=Data("broken".utf8);try broken.write(to:file)
        let bad=AIConnectionStore(file:file,secrets:secrets);XCTAssertTrue(bad.loadFailed);XCTAssertThrowsError(try bad.add(name:"上書き禁止",clientID:nil))
        XCTAssertEqual(try Data(contentsOf:file),broken)
    }
    func testUnknownModelCapabilitiesAndDuplicateIDs()throws {
        let data=try json(["models":[["slug":"unknown","display_name":"未知","visibility":"list","supported_reasoning_levels":[["effort":"invented"]]]]])
        XCTAssertEqual(try AIConnectionModel.catalog(data).first?.efforts,[])
        let row=["slug":"dup","display_name":"D","visibility":"list"]
        XCTAssertThrowsError(try AIConnectionModel.catalog(json(["models":[row,row]])))
    }

    func testAutomaticNameUsesVerifiedAccountAndReconnectDoesNotSuffix()async throws {
        var row=try store.record(id);row.name="ChatGPT";row.automaticallyNamed=true;try store.update(row)
        let named=AIChatGPTConnection(store:store,http:http,browser:browser,verify:{_,_,_,_,_ in AIChatGPTIdentity(subject:"subject-fixture",name:"花子")})
        try await named.connect(id);XCTAssertEqual(try store.record(id).name,"花子のChatGPT")
        try await named.signOut(id);try await named.connect(id)
        XCTAssertEqual(try store.record(id).name,"花子のChatGPT");XCTAssertEqual(store.records.count,1)
        let query=URLComponents(url:try XCTUnwrap(browser.lastURL),resolvingAgainstBaseURL:false)!.queryItems!
        XCTAssertEqual(query.first{$0.name=="client_id"}?.value,"oaiapp_fixture")
    }
    func testAutomaticNameCollisionOnlyForSeparateRecordsAndMissingNameFallback()throws {
        let a=try store.addChatGPT(),b=try store.addChatGPT()
        XCTAssertEqual(try store.record(a).name,"ChatGPT");XCTAssertEqual(try store.record(b).name,"ChatGPT(2)")
        var first=try store.record(a);store.applyInitialAccountName("花子",to:&first);try store.update(first)
        var second=try store.record(b);store.applyInitialAccountName("花子",to:&second);try store.update(second)
        XCTAssertEqual(first.name,"花子のChatGPT");XCTAssertEqual(second.name,"花子のChatGPT(2)")
        store.applyInitialAccountName("花子",to:&second);XCTAssertEqual(second.name,"花子のChatGPT(2)")
        let c=try store.addChatGPT();var missing=try store.record(c);store.applyInitialAccountName(nil,to:&missing);XCTAssertEqual(missing.name,"ChatGPT")
        XCTAssertTrue(http.requests.isEmpty);XCTAssertEqual(browser.count,0)
    }
    func testOnlyUnregisteredChatGPTConnectionsCanBeRemovedLocally() throws {
        let first = try store.addChatGPT()
        let second = try store.addChatGPT()
        let registered = try store.add(name: "Registered", clientID: "oaiapp_other")
        let compatible = try store.addCompatible(baseURL: "https://fixture.invalid/v1", key: "")
        try store.signOutLocally(registered)
        XCTAssertThrowsError(try store.removeUnregisteredChatGPT(registered))
        XCTAssertThrowsError(try store.removeUnregisteredChatGPT(compatible))
        try store.removeUnregisteredChatGPT(second)
        try store.removeUnregisteredChatGPT(first)
        XCTAssertThrowsError(try store.record(first))
        XCTAssertThrowsError(try store.record(second))
        XCTAssertEqual(try store.record(registered).clientID, "oaiapp_other")
        XCTAssertEqual(try store.record(compatible).provider, .openAICompatible)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(browser.count, 0)
    }

    func testRenamedConnectionSurvivesRefreshAndReconnect()async throws {
        var row=try store.record(id);row.automaticallyNamed=true;try store.update(row)
        let named=AIChatGPTConnection(store:store,http:http,browser:browser,verify:{_,_,_,_,_ in AIChatGPTIdentity(subject:"subject-fixture",name:"花子")})
        try await named.connect(id);try store.rename(id,to:"自分の接続")
        var tokens=try XCTUnwrap(store.tokens(id));tokens.expiry=Date.distantPast;try store.saveTokens(tokens,id:id)
        try await named.loadModels(id);XCTAssertEqual(try store.record(id).name,"自分の接続")
        try await named.connect(id);XCTAssertEqual(try store.record(id).name,"自分の接続");XCTAssertEqual(store.records.count,1)
    }
    func testLegacyNameMetadataRemainsDecodableAndIsNotRenamed()throws {
        let encoded=try JSONEncoder().encode(try store.record(id))
        var obj=try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [String:Any]);obj.removeValue(forKey:"automaticallyNamed");obj.removeValue(forKey:"automaticAccountNameApplied")
        var legacy=try JSONDecoder().decode(AIConnectionRecord.self,from:json(obj));let name=legacy.name
        store.applyInitialAccountName("花子",to:&legacy);XCTAssertEqual(legacy.name,name)
    }
    func testWhitespaceAccountNameAndUserNameLengthSafety()throws {
        let id=try store.addChatGPT();var row=try store.record(id);store.applyInitialAccountName(" \n\t ",to:&row);XCTAssertEqual(row.name,"ChatGPT")
        let another=try store.addChatGPT();var long=try store.record(another);store.applyInitialAccountName(String(repeating:"あ",count:300),to:&long);XCTAssertLessThanOrEqual(long.name.count,100)
    }

}


extension AIConnectionTest {
    func testExitNameDraftPersistsAndInvalidRetainsOriginal() throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),id=try store.addChatGPT(),other=try store.addChatGPT()
        store.saveNameDraft(" 私の接続 ",id:id);XCTAssertEqual(try store.record(id).name,"私の接続")
        for bad in [" ",String(repeating:"x",count:101)]{store.saveNameDraft(bad,id:id);XCTAssertEqual(try store.record(id).name,"私の接続");XCTAssertNotNil(store.connectionSaveNotice)}
        XCTAssertNotEqual(try store.record(other).name,"私の接続");XCTAssertNil(try store.record(id).clientID)
    }
    func testDeclaredDefaultOnlyAndPreservedSelection() throws {
        var row=AIConnectionRecord(name:"test")
        row.updateModels([.init(id:"a",name:"a",efforts:[]),.init(id:"b",name:"b",efforts:[])])
        XCTAssertEqual(row.modelID,"")
        row.updateModels([.init(id:"a",name:"a",efforts:[]),.init(id:"b",name:"b",efforts:[],isDefault:true)])
        XCTAssertEqual(row.modelID,"b")
        row.selectModel("a");row.updateModels([.init(id:"a",name:"a",efforts:[]),.init(id:"b",name:"b",efforts:[],isDefault:true)]);XCTAssertEqual(row.modelID,"a")
        row.selectModel("");row.updateModels([.init(id:"a",name:"a",efforts:[],isDefault:true),.init(id:"b",name:"b",efforts:[],isDefault:true)]);XCTAssertEqual(row.modelID,"")
    }
    func testCompatibleReadinessRequiresValidatedEndpointAndInvalidatesChanges() async throws {
        let store=AIConnectionStore(file:nil,secrets:AIMemorySecrets()),id=try store.addCompatible(baseURL:"https://fixture.invalid",key:"")
        var row=try store.record(id);row.models=[.init(id:"a",name:"a",efforts:[])];row.modelID="a";try store.update(row)
        XCTAssertFalse(try store.record(id).compatibleTestReady)
        let http=HTTP();http.answer={_ in (Data("{\"data\":[{\"id\":\"a\"}],\"default_model\":\"a\"}".utf8),200)}
        let client=AICompatibleConnection(store:store,http:http);try await client.loadModels(id)
        XCTAssertTrue(try store.record(id).compatibleTestReady)
        try store.updateCompatible(id,baseURL:"https://another.invalid",key:nil,context:nil)
        XCTAssertFalse(try store.record(id).compatibleTestReady);XCTAssertTrue(try store.record(id).models.isEmpty)
    }
}


extension AIConnectionTest {
    func testExplicitDefaultRequiresBooleanOrNamedServerDefault() {
        XCTAssertFalse(AIConnectionModel.explicitDefault(NSNumber(value:1)))
        XCTAssertTrue(AIConnectionModel.explicitDefault(true));XCTAssertFalse(AIConnectionModel.explicitDefault("true"))
    }
}


extension AIConnectionTest {
    func testPCCSettingsAndCapacityNeverConnect() async throws {
        let pccID=try store.addPrivateCloudCompute()
        let row=try store.record(pccID)
        XCTAssertEqual(row.provider,.privateCloudCompute)
        XCTAssertEqual(row.modelID,"apple-pcc")
        XCTAssertNil(try store.apiKey(pccID))
        let compatible=AICompatibleConnection(store:store,http:http)
        let client=try AIConfiguredAnalysisClient(store:store,id:pccID,chatGPT:connection,compatible:compatible)
        XCTAssertTrue(client.recordsResponseBody);XCTAssertTrue(client.recordsRequestBody)
        let otherID=try store.add(name:"synthetic-other",clientID:"synthetic-other")
        let other=try AIConfiguredAnalysisClient(store:store,id:otherID,chatGPT:connection,compatible:compatible)
        XCTAssertFalse(other.recordsRequestBody)
        let capacity=try await client.prepareCapacity(fallback:8192)
        XCTAssertEqual(capacity.context,32768)
        XCTAssertTrue(http.requests.isEmpty)
        XCTAssertEqual(browser.count,0)
        let encoded=try JSONEncoder().encode(row)
        XCTAssertEqual(try JSONDecoder().decode(AIConnectionRecord.self,from:encoded),row)
    }
    func testPCCMockCompletionQuotaAndTimeoutDoNotRetry() async throws {
        let prompt=AIAnalysisPrompt(system:"synthetic",user:"synthetic",outputBudget:100)
        var calls=0
        let result=try await AIPCCConnection.complete(prompt,timeout:1){_ in calls+=1;return "OK"}
        XCTAssertEqual(result,"OK")
        do {_ = try await AIPCCConnection.complete(prompt,timeout:1){_ in calls+=1;throw AIPCCError.quota};XCTFail("quota lost")}
        catch AIPCCError.quota {}
        XCTAssertEqual(calls,2)
        do {_ = try await AIPCCConnection.complete(prompt,timeout:0.01){_ in try await Task.sleep(nanoseconds:1_000_000_000);return "late"};XCTFail("timeout lost")}
        catch AIPCCError.timeout {}
        XCTAssertTrue(http.requests.isEmpty)
    }
}


extension AIConnectionTest {
    func testPCCFailuresHaveProviderSpecificMessages() {
        let safety=AIChatGPTConnection.errorMessage(AIPCCError.guardrailViolation)
        XCTAssertTrue(safety.contains("安全性判定"))
        XCTAssertTrue(safety.contains("この分析要求は拒否されました"))
        XCTAssertTrue(safety.contains("結果は取得できていません"))
        XCTAssertFalse(safety.contains("新しい登録"))
        XCTAssertFalse(safety.contains("通信状態と許可"))
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIPCCError.quota).contains("利用枠"))
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIPCCError.timeout).contains("待機時間"))
        XCTAssertTrue(AIChatGPTConnection.errorMessage(AIPCCError.network).contains("通信に失敗"))
    }
    func testPCCFailureRecordHasConnectionAndNoPayload() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:directory)}
        let logs=AIResponseLogStore(file:directory.appendingPathComponent("records.json"))
        let connectionID=UUID().uuidString
        let fields=["kind":"guardrailViolation","domain":"FoundationModels.LanguageModelError","code":"2","requestID":UUID().uuidString,"elapsedMs":"11279","response":"SYNTHETIC_SECRET_RESPONSE","debugDescription":"SYNTHETIC_SECRET_DESCRIPTION","userInfo":"SYNTHETIC_SECRET_USERINFO"]
        XCTAssertNotNil(AIPCCConnection.recordFailure(fields:fields,connectionID:connectionID,logStore:logs))
        let rows=try logs.load()
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(rows[0].connectionID,connectionID)
        XCTAssertEqual(rows[0].reason,"PCC-guardrailViolation")
        XCTAssertEqual(rows[0].response,"")
        XCTAssertEqual(rows[0].originalBytes,0)
        XCTAssertEqual(rows[0].details?["code"],"2")
        XCTAssertFalse(String(decoding:try Data(contentsOf:logs.file),as:UTF8.self).contains("SYNTHETIC_SECRET"))
        XCTAssertTrue(http.requests.isEmpty)
    }
}

#if canImport(FoundationModels) && compiler(>=6.4)
import FoundationModels
extension AIConnectionTest {
    func testPCCSyntheticSDKErrorsDoNotConstructModel() throws {
        guard #available(iOS 27,*) else{throw XCTSkip("SDK error types require iOS 27")}
        let safety=LanguageModelError.guardrailViolation(.init(debugDescription:"SYNTHETIC_SECRET",metadata:["body":"SYNTHETIC_SECRET"]))
        let result=AIPCCConnection.diagnose(safety)
        XCTAssertEqual(result.mapped as? AIPCCError,.guardrailViolation)
        XCTAssertEqual(result.fields["kind"],"guardrailViolation")
        XCTAssertEqual(result.fields["domain"],"FoundationModels.LanguageModelError")
        XCTAssertEqual(result.fields["code"],"2")
        XCTAssertFalse(result.fields.values.contains{$0.contains("SYNTHETIC_SECRET")})
        let date=Date(timeIntervalSince1970:1_800_000_000)
        let quota=PrivateCloudComputeLanguageModel.Error.quotaLimitReached(.init(resetDate:date,debugDescription:"SYNTHETIC_SECRET"))
        let limited=AIPCCConnection.diagnose(quota)
        XCTAssertEqual(limited.mapped as? AIPCCError,.quota)
        XCTAssertEqual(limited.fields["resetDate"],ISO8601DateFormatter().string(from:date))
        let refusal=LanguageModelError.refusal(.init(explanation:"SYNTHETIC_SECRET",debugDescription:"SYNTHETIC_SECRET"))
        XCTAssertEqual(AIPCCConnection.diagnose(refusal).mapped as? AIPCCError,.refusal)
        let context=LanguageModelError.contextSizeExceeded(.init(contextSize:32768,tokenCount:40000,debugDescription:"SYNTHETIC_SECRET"))
        XCTAssertEqual(AIPCCConnection.diagnose(context).mapped as? AIPCCError,.contextSizeExceeded)
        XCTAssertTrue(http.requests.isEmpty)
    }
}
#endif


extension AIConnectionTest {
    func testPCCDebugConsoleReconstructsLongUnicodeResponseWithoutTruncation() throws {
        let response=String(repeating:"{\"people\":[]}\n日本語👩🏽‍💻e\u{301}\r\n\u{0}\u{1b}[31m",count:5000)
        var writes:[String]=[]
        AIPCCResponseConsole.emit(response,requestID:"synthetic-console",write:{writes.append($0)})
        let encoded=writes.filter{$0.hasPrefix("[PCC_RAW_RESPONSE_BASE64 ")}
        XCTAssertGreaterThan(encoded.count,100)
        var restored=Data()
        for (index,line) in encoded.enumerated() {
            XCTAssertLessThan(line.utf8.count,1600)
            XCTAssertFalse(line.contains("\n"))
            XCTAssertTrue(line.contains("part:\(index+1)/".replacingOccurrences(of:":",with:"=")))
            XCTAssertTrue(line.contains("offset=\(restored.count) "))
            let boundary=try XCTUnwrap(line.range(of:"] "))
            let bytes=try XCTUnwrap(Data(base64Encoded:String(line[boundary.upperBound...])))
            XCTAssertLessThanOrEqual(bytes.count,768)
            XCTAssertNotNil(String(data:bytes,encoding:.utf8))
            restored.append(bytes)
        }
        XCTAssertEqual(restored,Data(response.utf8))
        XCTAssertTrue(writes.first!.contains("utf8Bytes=\(restored.count) "))
        XCTAssertTrue(writes.last!.contains("sha256="+AIAnalysisSnapshot.digest(response)))
        XCTAssertEqual(writes.filter{$0.hasPrefix("[PCC_RAW_RESPONSE_TEXT ")}.count,encoded.count)
        XCTAssertTrue(http.requests.isEmpty)
    }
    func testPCCDebugConsolePreservesShortRawJSONAndEmptyResponse() throws {
        let response=#"{"people":[],"note":"synthetic"}"#
        var writes:[String]=[]
        AIPCCResponseConsole.emit(response,requestID:"short",write:{writes.append($0)})
        XCTAssertTrue(writes.contains{$0.hasPrefix("[PCC_RAW_RESPONSE_TEXT ") && $0.contains("\n"+response+"\n")})
        XCTAssertTrue(writes.last!.hasPrefix("[PCC_RAW_RESPONSE_END "))
        writes=[]
        AIPCCResponseConsole.emit("",requestID:"empty",write:{writes.append($0)})
        XCTAssertTrue(writes.first!.contains("utf8Bytes=0 parts=1"))
        XCTAssertEqual(writes.filter{$0.hasPrefix("[PCC_RAW_RESPONSE_BASE64 ")}.count,1)
        XCTAssertTrue(http.requests.isEmpty)
    }
}


extension AIConnectionTest {
    func testPCCRegistrationEligibilityDoesNotHideTemporaryStates() {
        XCTAssertFalse(AIPCCRegistrationEligibility.shouldOffer(osSupported:false,device:.eligible))
        XCTAssertFalse(AIPCCRegistrationEligibility.shouldOffer(osSupported:true,device:.notEligible))
        XCTAssertTrue(AIPCCRegistrationEligibility.shouldOffer(osSupported:true,device:.eligible))
        XCTAssertTrue(AIPCCRegistrationEligibility.shouldOffer(osSupported:true,device:.temporarilyUnavailable))
        XCTAssertTrue(AIPCCRegistrationEligibility.shouldOffer(osSupported:true,device:.unknown))
    }
    func testPCCAddIsIdempotentAndDeleteReenablesWithoutChangingOtherConnections() throws {
        let compatible=try store.addCompatible(baseURL:"https://fixture.invalid",key:"synthetic-key",backend:.lmStudio)
        let before=try store.record(compatible),pcc=try store.addPrivateCloudCompute()
        XCTAssertTrue(store.hasPrivateCloudCompute)
        XCTAssertEqual(try store.addPrivateCloudCompute(),pcc)
        XCTAssertEqual(store.records.filter{$0.provider == .privateCloudCompute}.count,1)
        var changed=try store.record(compatible);changed.provider = .privateCloudCompute
        XCTAssertThrowsError(try store.update(changed))
        XCTAssertThrowsError(try store.removePrivateCloudCompute(compatible))
        try store.removePrivateCloudCompute(pcc)
        XCTAssertFalse(store.hasPrivateCloudCompute)
        XCTAssertEqual(try store.record(compatible),before)
        XCTAssertEqual(try store.apiKey(compatible),"synthetic-key")
        XCTAssertEqual(try store.record(compatible).compatibleBackend,.lmStudio)
        XCTAssertNotEqual(try store.addPrivateCloudCompute(),pcc)
        XCTAssertTrue(http.requests.isEmpty)
    }
}
