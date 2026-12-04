import Foundation
import CloudKit
import RealmSwift
import Darwin
final class Fixture: Object, CKRecordConvertible, CKRecordRecoverable {
    @objc dynamic var id = ""
    @objc dynamic var value = 0
    @objc dynamic var isDeleted = false
    let filters = List<String>()
    let retained = List<String>()
    override static func primaryKey() -> String? { "id" }
}
enum Injected: Error { case localTransaction }
precondition(setenv("REALM_DISABLE_UPDATE_CHECKER", "1", 1) == 0)
precondition(String(cString: getenv("REALM_DISABLE_UPDATE_CHECKER")) == "1")
let report = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
if let report { try Data("UPDATE-CHECKER-DISABLED\n".utf8).write(to: report, options: .atomic) }
print("Realm SDK updater disabled"); fflush(stdout)
let config = Realm.Configuration(inMemoryIdentifier:"ack-fixture-" + UUID().uuidString, objectTypes:[Fixture.self])
let realm = try Realm(configuration:config)
let sync = SyncObject<Fixture,Object,Object,Object>(realmConfiguration:config,type:Fixture.self)
func record(_ id: String, value: Int) -> CKRecord {
    let r = CKRecord(recordType:Fixture.recordType,recordID:CKRecord.ID(recordName:id,zoneID:Fixture.zoneID))
    r["id"] = id
    r["value"] = value
    return r
}
sync.registerLocalDatabase()
sync.pipeToEngine = { _,_ in fatalError("Remote apply echoed outbound") }
try sync.apply(record:record("A",value:1))
realm.refresh()
precondition(realm.object(ofType:Fixture.self,forPrimaryKey:"A")?.value == 1)
var failOnce = true
sync.beforeInboundCommitForTesting = {
    if failOnce { failOnce = false; throw Injected.localTransaction }
}
do { try sync.apply(record:record("B",value:2)); fatalError("must fail") }
catch Injected.localTransaction { }
realm.refresh()
precondition(realm.object(ofType:Fixture.self,forPrimaryKey:"B") == nil)
try sync.apply(record:record("A",value:1))
try sync.apply(record:record("B",value:2))
realm.refresh()
precondition(realm.objects(Fixture.self).count == 2)
precondition(realm.object(ofType:Fixture.self,forPrimaryKey:"B")?.value == 2)
let malformed = record("C",value:3)
malformed["id"] = "D"
do { try sync.apply(record:malformed); fatalError("primary key mismatch") }
catch PrivatePullFailure.invalidRecord { }
realm.refresh()
precondition(realm.objects(Fixture.self).count == 2)
// Capture the same outbound CKRecord produced by IceCream after an actual
// Realm list edit; hand-write neither the empty field nor its change bit.
let outbound = DispatchSemaphore(value: 0)
var captured: CKRecord?
sync.pipeToEngine = { records, deletions in
    precondition(records.count == 1 && deletions.isEmpty)
    captured = records.first
    outbound.signal()
}
func outboundRecord() -> CKRecord {
    precondition(outbound.wait(timeout: .now() + 5) == .success)
    return captured!
}
let edited = Fixture()
edited.id = "filters"
edited.filters.append("old filter")
edited.retained.append("unrelated value")
try realm.write { realm.add(edited) }
let populated = outboundRecord()
precondition((populated["filters"] as? [String]) == ["old filter"])
try realm.write { edited.filters.removeAll() }
let cleared = outboundRecord()
precondition(cleared.recordID == populated.recordID)
precondition(cleared.changedKeys().contains("filters") && !cleared.allKeys().contains("filters"))
precondition(cleared["filters"] == nil)
precondition((cleared["retained"] as? [String]) == ["unrelated value"])
// Model the .changedKeys merge at the network boundary. A receiver of the
// resulting full record must remove the stale list without changing its sibling.
let replicaConfig = Realm.Configuration(inMemoryIdentifier: "list-peer-" + UUID().uuidString, objectTypes: [Fixture.self])
let replica = try Realm(configuration: replicaConfig)
let replicaSync = SyncObject<Fixture,Object,Object,Object>(realmConfiguration: replicaConfig, type: Fixture.self)
try replicaSync.apply(record: populated)
replica.refresh()
precondition(replica.object(ofType: Fixture.self, forPrimaryKey: edited.id)?.filters.count == 1)
let merged = CKRecord(recordType: populated.recordType, recordID: populated.recordID)
for key in populated.allKeys() { merged[key] = populated[key] }
for key in cleared.changedKeys() { merged[key] = cleared[key] }
try replicaSync.apply(record: merged)
replica.refresh()
let received = replica.object(ofType: Fixture.self, forPrimaryKey: edited.id)!
precondition(received.filters.isEmpty && Array(received.retained) == ["unrelated value"])
print("PASS Realm List<String> clear: observed outbound changed key, simulated merge, receiver clears stale values")
let assetRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ack-asset-fixture-" + UUID().uuidString, isDirectory:true)
try FileManager.default.createDirectory(at:assetRoot,withIntermediateDirectories:false)
let expected = assetRoot.appendingPathComponent("asset")
let incoming = assetRoot.appendingPathComponent("incoming")
try Data([0x01]).write(to:expected)
precondition(!CreamAsset.installReceivedFile(at:incoming,to:expected))
let stillOld = try Data(contentsOf:expected)
precondition(stillOld == Data([0x01]))
try Data([0x02,0x03]).write(to:incoming)
precondition(CreamAsset.installReceivedFile(at:incoming,to:expected))
let replaced = try Data(contentsOf:expected)
precondition(replaced == Data([0x02,0x03]))
try FileManager.default.removeItem(at:assetRoot)
print("PASS exact asset stage: failed copy preserves old bytes; successful copy replaces file")
print("PASS real in-memory Realm: A durable, B transaction rolled back, exact replay A/B stable, no feedback, wrong primary key rejected")

// Use the real asset writer, Realm transaction, and IceCream parser. Inbound
// must be fenced even before the asynchronous Realm observer can run.
final class ProtectedFixture: Object, CKRecordConvertible, CKRecordRecoverable, IceCreamTracksAssetUpload {
    @objc dynamic var id = ""
    @objc dynamic var isDeleted = false
    @objc dynamic var body: CreamAsset?
    override static func primaryKey() -> String? { "id" }
}
let suite = "icecream-asset-test-" + UUID().uuidString
LocalAssetUploadFence.defaults = UserDefaults(suiteName: suite)!
let protectedConfig = Realm.Configuration(inMemoryIdentifier: suite, objectTypes: [ProtectedFixture.self, CreamAsset.self])
let protectedRealm = try Realm(configuration: protectedConfig)
let receiver = SyncObject<ProtectedFixture, Object, Object, Object>(
    realmConfiguration: protectedConfig, type: ProtectedFixture.self, protectLocalAssetWrites: true)
let local = ProtectedFixture()
local.id = UUID().uuidString
let id = local.recordID
let staleFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try Data("201…299".utf8).write(to: staleFile)
let stale = CKRecord(recordType: ProtectedFixture.recordType, recordID: id)
stale["id"] = local.id
stale["isDeleted"] = false
stale["body"] = CKAsset(fileURL: staleFile)
try receiver.apply(record: stale)

func edit(_ last: Int) throws -> CKRecord {
    try protectedRealm.write {
        let row = protectedRealm.object(ofType: ProtectedFixture.self, forPrimaryKey: local.id)!
        row.body = CreamAsset.create(object: row, propName: "", data: Data("201…\(last)".utf8), protectPendingUpload: true)!
    }
    return protectedRealm.object(ofType: ProtectedFixture.self, forPrimaryKey: local.id)!.record
}
func expectBody(_ last: Int) {
    protectedRealm.refresh()
    let row = protectedRealm.object(ofType: ProtectedFixture.self, forPrimaryKey: local.id)!
    precondition(row.body?.storedData() == Data("201…\(last)".utf8))
}
func revision() -> UUID {
    LocalAssetUploadFence.outstanding(in: [id.zoneID]).first(where: { $0.id == id })!.revision
}
let write300 = try edit(300)
let localPath = (write300["body"] as! CKAsset).fileURL!
LocalAssetUploadFence.register([write300], operation: "older")
do { try receiver.apply(record: stale); fatalError("old 299 must be deferred") }
catch IceCreamAssetReceiveDeferred.localWriteNotReconciled {}
expectBody(300)
let write301 = try edit(301)
LocalAssetUploadFence.register([write301], operation: "latest")
precondition(!LocalAssetUploadFence.acknowledge([id], operation: "older"))
do { try receiver.applyDeletion(recordID: id); fatalError("old deletion must be deferred") }
catch IceCreamAssetReceiveDeferred.localWriteNotReconciled {}
expectBody(301)
precondition(LocalAssetUploadFence.acknowledge([id], operation: "latest"))
let oldRefresh = revision()
do { try receiver.apply(record: stale); fatalError("a pre-ACK pull cannot apply after ACK either") }
catch IceCreamAssetReceiveDeferred.localWriteNotReconciled {}

let write302 = try edit(302)
LocalAssetUploadFence.register([write302], operation: "latest-again")
do { try receiver.applyReconciledAsset(record: stale, revision: oldRefresh); fatalError("stale direct read") }
catch IceCreamAssetReceiveDeferred.localWriteNotReconciled {}
expectBody(302)
precondition(LocalAssetUploadFence.acknowledge([id], operation: "latest-again"))
// The journal is recoverable from the persisted defaults, not from the
// callback or its in-memory CKRecord.
LocalAssetUploadFence.defaults = UserDefaults(suiteName: suite)!
let acknowledged = revision()
let freshFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try Data("201…303".utf8).write(to: freshFile)
let fresh = CKRecord(recordType: ProtectedFixture.recordType, recordID: id)
fresh["id"] = local.id
fresh["isDeleted"] = false
fresh["body"] = CKAsset(fileURL: freshFile)
try receiver.applyReconciledAsset(record: fresh, revision: acknowledged)
expectBody(303)
precondition(LocalAssetUploadFence.outstanding(in: [id.zoneID]).isEmpty)
let remotePath = protectedRealm.object(ofType: ProtectedFixture.self, forPrimaryKey: local.id)!.body!.filePath
try receiver.applyDeletion(recordID: id)
protectedRealm.refresh()
precondition(protectedRealm.object(ofType: ProtectedFixture.self, forPrimaryKey: local.id) == nil)
for file in [localPath, remotePath, staleFile, freshFile] { try? FileManager.default.removeItem(at: file) }
LocalAssetUploadFence.defaults.removePersistentDomain(forName: suite)
print("PASS protected asset: pending edits, newer send, old ACK, fresh fetch, and remote deletion")
if let report { try Data("UPDATE-CHECKER-DISABLED\nPASS_ASSET\nPASS_REALM\nPASS_EMPTY_STRING_LIST\nPASS_LOCAL_ASSET_FENCE\n".utf8).write(to: report, options: .atomic) }
fflush(stdout)
exit(0)
