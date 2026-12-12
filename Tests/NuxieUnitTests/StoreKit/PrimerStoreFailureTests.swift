import Foundation
import StoreKit
import XCTest
@testable import Nuxie

/// A product request's error as a Nux Experience's `nuxie/store` hears it:
/// the product service hands its errors on normalized (no connection is
/// `networkUnavailable`, anything it does not name is `unknown` around the
/// cause), so each form a missing connection or a timeout reaches the Nux
/// store in is named.
final class PrimerStoreFailureTests: XCTestCase {
    func testNoConnectionIsOfflineInEachFormItArrives() {
        let forms: [any Error] = [
            StoreKitError.networkUnavailable,
            URLError(.notConnectedToInternet),
            URLError(.networkConnectionLost),
            URLError(.dataNotAllowed),
            StoreKitError.unknown(underlying: URLError(.notConnectedToInternet)),
            StoreKitError.productsRequestFailed(URLError(.networkConnectionLost)),
            StoreKit.StoreKitError.networkError(URLError(.notConnectedToInternet)),
            StoreKitError.from(storeKit2Error: URLError(.notConnectedToInternet)),
        ]
        for error in forms {
            XCTAssertEqual(PrimerStoreFailure(storeError: error), .offline, "\(error)")
        }
    }

    func testRunningOutOfTimeIsTimeoutInEachFormItArrives() {
        let forms: [any Error] = [
            StoreKitError.timeout,
            URLError(.timedOut),
            StoreKitError.unknown(underlying: URLError(.timedOut)),
            StoreKitError.from(storeKit2Error: URLError(.timedOut)),
            StoreKit.StoreKitError.networkError(URLError(.timedOut)),
        ]
        for error in forms {
            XCTAssertEqual(PrimerStoreFailure(storeError: error), .timeout, "\(error)")
        }
    }

    func testAnythingElseIsOther() {
        let forms: [any Error] = [
            StoreKitError.noProductsAvailable,
            StoreKitError.unknown(underlying: CocoaError(.fileReadUnknown)),
            StoreKitError.unknown(underlying: nil),
            URLError(.badServerResponse),
        ]
        for error in forms {
            guard case .other = PrimerStoreFailure(storeError: error) else {
                return XCTFail("\(error) is not other")
            }
        }
    }
}
