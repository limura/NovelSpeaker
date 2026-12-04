import CloudKit
import Foundation
import Darwin

final class Sink: DurablePrivateSyncable {
    let recordType = "RealmStoryBulk"
    let zoneID = CKRecordZone.ID(zoneName: "RealmStoryBulksZone")
    var zoneChangesToken: CKServerChangeToken?
    var isCustomZoneCreated = true
    var pipeToEngine: (([CKRecord], [CKRecord.ID]) -> Void)?
    var applied = false
    func registerLocalDatabase() {}
    func cleanUp() {}
    func add(record: CKRecord) { fatalError("legacy path") }
    func delete(recordID: CKRecord.ID) { fatalError("legacy path") }
    func resolvePendingRelationships() {}
    func pushLocalObjectsToCloudKit() {}
    func apply(record: CKRecord) throws { applied = true }
    func applyDeletion(recordID: CKRecord.ID) throws {}
}

let sink = Sink()
let manager = PrivateDatabaseManager(testObjects: [sink])
let book = CKRecord.ID(recordName: "200:synthetic", zoneID: sink.zoneID)
let toDelete = CKRecord.ID(recordName: "100:synthetic", zoneID: sink.zoneID)
let unrelated = CKRecord.ID(recordName: "not-story", zoneID: CKRecordZone.ID(zoneName: "other-zone"))
let record = CKRecord(recordType: sink.recordType, recordID: book)
let ignored = CKRecord(recordType: "Other", recordID: unrelated)
let failure = NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)
var log: [IceCreamStoryBulkTransportDiagnostics.Event] = []
IceCreamStoryBulkTransportDiagnostics.setObserver { event in
    if event.phase == "downloadFetched" { precondition(!sink.applied) }
    log.append(event)
}
let upload = IceCreamStoryBulkTransportDiagnostics.newOperation()
IceCreamStoryBulkTransportDiagnostics.startModify("uploadSubmitted", operation: upload, records: [record, ignored], deletes: [toDelete])
IceCreamStoryBulkTransportDiagnostics.finishModify(operation: upload, records: [record, ignored], deletes: [toDelete],
    saved: [record], deleted: nil, error: failure)
precondition(log.map(\.phase) == ["uploadSubmittedSave", "uploadSubmittedDelete", "uploadSaveAcknowledged", "uploadDeleteFailed"])
precondition(log.allSatisfy { $0.operation == upload && $0.recordID != unrelated })
precondition(log.last?.cloudKitCode == CKError.networkFailure.rawValue)

manager.submitPullForTesting = { operation in
    DispatchQueue.global().async {
        if let db = operation as? CKFetchDatabaseChangesOperation {
            db.fetchDatabaseChangesCompletionBlock?(nil, false, nil)
        } else if let zone = operation as? CKFetchRecordZoneChangesOperation {
            zone.recordWasChangedBlock?(book, .success(record))
            zone.recordWasChangedBlock?(toDelete, .failure(failure))
            zone.recordWithIDWasDeletedBlock?(toDelete, sink.recordType)
            zone.fetchRecordZoneChangesCompletionBlock?(nil)
        } else { fatalError("unexpected operation") }
    }
}
manager.fetchChangesInDatabase { error in
    precondition((error as NSError?)?.code == CKError.networkFailure.rawValue)
    precondition(sink.applied)
    let pulled = Array(log.suffix(3))
    precondition(pulled.map(\.phase) == ["downloadFetched", "downloadRecordFailed", "downloadDeleteSkippedAfterError"])
    precondition(Set(pulled.map(\.operation)).count == 1 && pulled.first?.operation != upload)
    print("PASS story-only IceCream transport events; submitted and acknowledged/failed uploads; fetch before apply; skipped delete")
    exit(0)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 8) { fatalError("timed out") }
dispatchMain()
