import CloudKit
import Foundation
import Darwin

final class Receiver: IceCreamProtectedAssetReceiver {
    let recordType = "Fixture"
    let zoneID = CKRecordZone.ID(zoneName: "AssetProtection")
    var zoneChangesToken: CKServerChangeToken?
    var isCustomZoneCreated = true
    var pipeToEngine: (([CKRecord], [CKRecord.ID]) -> Void)?
    var ordinary: [String] = []
    var reconciled: [String] = []
    func registerLocalDatabase() {}
    func cleanUp() {}
    func add(record: CKRecord) { fatalError("legacy apply") }
    func delete(recordID: CKRecord.ID) { fatalError("legacy delete") }
    func resolvePendingRelationships() {}
    func pushLocalObjectsToCloudKit() {}

    func apply(record: CKRecord) throws {
        guard LocalAssetUploadFence.permitsReceive(record.recordID, revision: nil) else {
            throw IceCreamAssetReceiveDeferred.localWriteNotReconciled
        }
        ordinary.append(record.recordID.recordName)
    }
    func applyDeletion(recordID: CKRecord.ID) throws {
        fatalError("unexpected deletion")
    }
    func applyReconciledAsset(record: CKRecord, revision: UUID) throws {
        let id = record.recordID
        precondition(LocalAssetUploadFence.permitsReceive(id, revision: revision))
        precondition((record["last"] as? Int) == 300)
        reconciled.append(id.recordName)
        LocalAssetUploadFence.finish(id, revision: revision)
    }
    func applyReconciledAssetDeletion(recordID: CKRecord.ID, revision: UUID) throws {
        fatalError("unexpected reconciliation deletion")
    }
}

let name = "icecream-fence-" + UUID().uuidString
LocalAssetUploadFence.defaults = UserDefaults(suiteName: name)!
let receiver = Receiver()
let manager = PrivateDatabaseManager(testObjects: [receiver])
let book = CKRecord.ID(recordName: "book", zoneID: receiver.zoneID)
let unrelated = CKRecord.ID(recordName: "unrelated", zoneID: receiver.zoneID)
let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(name)
try Data("asset".utf8).write(to: fixture)
func record(_ id: CKRecord.ID, _ last: Int) -> CKRecord {
    let r = CKRecord(recordType: receiver.recordType, recordID: id)
    r["last"] = last
    r["file"] = CKAsset(fileURL: fixture)
    return r
}
func write(_ operation: String, last: Int) {
    LocalAssetUploadFence.writing(book, fileName: fixture.lastPathComponent) {}
    let r = record(book, last)
    LocalAssetUploadFence.stamp(r)
    LocalAssetUploadFence.register([r], operation: operation)
}
write("old", last: 299)
write("latest", last: 300)
var rechecked = false
manager.submitPullForTesting = { operation in
    if let db = operation as? CKFetchDatabaseChangesOperation {
        DispatchQueue.global().async { db.fetchDatabaseChangesCompletionBlock?(nil, false, nil) }
    } else if let pull = operation as? CKFetchRecordZoneChangesOperation {
        DispatchQueue.global().async {
            precondition(!LocalAssetUploadFence.acknowledge([book], operation: "old"))
            pull.recordWasChangedBlock?(book, .success(record(book, 299)))
            pull.recordWasChangedBlock?(unrelated, .success(record(unrelated, 20)))
            precondition(receiver.ordinary == ["unrelated"])
            precondition(LocalAssetUploadFence.acknowledge([book], operation: "latest"))
            manager.scheduleAssetReconciliation()
            // A delayed record callback from the same pull after ACK must still
            // be deferred, and the direct read must wait for the pull to end.
            pull.recordWasChangedBlock?(book, .success(record(book, 299)))
            precondition(receiver.ordinary == ["unrelated"] && !rechecked)
            pull.recordZoneFetchCompletionBlock?(receiver.zoneID, nil, nil, false, nil)
            pull.fetchRecordZoneChangesCompletionBlock?(nil)
        }
    } else if let fetch = operation as? CKFetchRecordsOperation {
        precondition(fetch.recordIDs == [book])
        rechecked = true
        DispatchQueue.global().async {
            fetch.perRecordResultBlock?(book, .success(record(book, 300)))
            fetch.fetchRecordsResultBlock?(.success(()))
            precondition(receiver.reconciled == ["book"])
            precondition(LocalAssetUploadFence.permitsReceive(book, revision: nil))
            LocalAssetUploadFence.defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: fixture)
            print("PASS late pull stays deferred across ACK; unrelated apply succeeds; fresh direct fetch clears fence")
            exit(0)
        }
    } else { fatalError("unexpected operation") }
}
manager.fetchChangesInDatabase { precondition($0 == nil) }
DispatchQueue.main.asyncAfter(deadline: .now() + 8) { fatalError("fence reconciliation timed out") }
dispatchMain()
