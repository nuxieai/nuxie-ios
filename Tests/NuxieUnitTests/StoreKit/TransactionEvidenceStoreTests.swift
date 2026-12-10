import Foundation
import XCTest
@testable import Nuxie

final class TransactionEvidenceStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TransactionEvidenceStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    func testEvidenceRoundTripAdmissionAndBackoff() {
        let scope = PurchaseStorageScope(appIdentifier: "com.nuxie.test", apiKey: "pk_test_1", testStoreEnabled: false)
        let store = TransactionEvidenceStore(customStoragePath: tempDir, scope: scope)
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let token = scope.appAccountToken(distinctId: "user_1")

        let entry = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "hdr.pay.sig",
            transactionId: "tx_1",
            originalTransactionId: "orig_1",
            productId: "com.app.pro",
            distinctId: "user_1",
            recordedAt: now,
            isRevoked: false,
            finishRequired: true,
            appAccountToken: token,
            reason: .purchase
        )

        XCTAssertTrue(store.save(["tx_1": entry]))
        guard case .value(let loaded) = store.load() else {
            return XCTFail("Expected stored evidence to load cleanly")
        }
        XCTAssertEqual(loaded["tx_1"], entry)
        XCTAssertTrue(entry.isUnsent)
        XCTAssertTrue(entry.unlocksEarly(for: "user_1"))

        let retried = entry.replacingAfterFailedSend(at: now)
        XCTAssertEqual(retried.sendAttempts, 1)
        XCTAssertNotNil(retried.retryDueAt)

        let answered = retried.replacing(answeredAt: now.addingTimeInterval(5))
        XCTAssertFalse(answered.isUnsent)
        XCTAssertTrue(answered.transactionJws.isEmpty, "Signed JWS must be dropped once server answers")
        XCTAssertEqual(answered.sendAttempts, 0)

        // Same payload preserves admissionId; changed reason mints a fresh admissionId.
        let sameAdmitted = entry.admitted(over: entry)
        XCTAssertEqual(sameAdmitted.admissionId, entry.admissionId)
        let restoreEntry = StoredTransactionEvidence(
            scope: scope,
            transactionJws: "hdr.pay.sig",
            transactionId: "tx_1",
            originalTransactionId: "orig_1",
            productId: "com.app.pro",
            distinctId: "user_1",
            recordedAt: now,
            isRevoked: false,
            finishRequired: true,
            appAccountToken: token,
            reason: .restore
        )
        let changedAdmitted = restoreEntry.admitted(over: entry)
        XCTAssertNotEqual(changedAdmitted.admissionId, entry.admissionId)
    }
}
