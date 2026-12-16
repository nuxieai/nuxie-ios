import Foundation
import Nux

package typealias PrimerSignatureEntry = NuxSignatureEntry
package typealias PrimerSignatureEnvelope = NuxSignatureEnvelope
package typealias PrimerPinnedPublicKey = Nux.PrimerPinnedPublicKey
package typealias PrimerVerifiedSignature = NuxVerifiedSignature
package typealias PrimerBundleSignatureVerifier = NuxSignatureVerifier
package typealias StrictJSONDuplicateKeyChecker = Nux.StrictJSONDuplicateKeyChecker
package typealias CatalogDuplicateKeyScan = Nux.CatalogDuplicateKeyScan

/// Environment-scoped Nuxie Cloud Ed25519 trust roots.
///
/// Release builds compile out development and staging keys so shipping apps
/// embed only production Nuxie public keys.
package enum PrimerTrustRoots {
    #if DEBUG
    package static let testOnlyDevKeyId = "TEST_ONLY_DEV_KEYPAIR"
    package static let testOnlyDevPublicKeyBase64 =
        "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI="

    package static let stagingKeyId = "nuxie-staging-2026-10-31"
    package static let stagingPublicKeyBase64 =
        "vI27ZxKfAvvqhjRgU5U51sMVlXcIOBURtZTFRFPsFTU="
    #endif

    package static let productionKeyId = "nuxie-experience-2026-07"
    package static let productionPublicKeyBase64 =
        "tcoCFOAFJLj7A5LJ+T/jWfnvpgvmP7vhDoaHZitBpiY="

    package static func keys(for environment: Environment) -> [PrimerPinnedPublicKey] {
        switch environment {
        case .production:
            return [
                mustPin(keyId: productionKeyId, base64: productionPublicKeyBase64),
            ]
        case .staging:
            #if DEBUG
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
            ]
            #else
            return []
            #endif
        case .development:
            #if DEBUG
            // Development defaults to SyncEndpoints.staging and also supports
            // local dev (`pnpm run dev`) signed with TEST_ONLY_DEV_KEYPAIR.
            return [
                mustPin(keyId: stagingKeyId, base64: stagingPublicKeyBase64),
                mustPin(keyId: testOnlyDevKeyId, base64: testOnlyDevPublicKeyBase64),
            ]
            #else
            return []
            #endif
        }
    }

    private static func mustPin(keyId: String, base64: String) -> PrimerPinnedPublicKey {
        guard let pin = PrimerPinnedPublicKey(keyId: keyId, publicKeyString: base64) else {
            preconditionFailure("Malformed built-in Nuxie trust root for \(keyId)")
        }
        return pin
    }
}
