import Foundation

enum APIEndpoint {
    case profile(ProfileRequest)
    case event(EventRequest)
    case batch(BatchRequest)
    case checkFeature(FeatureCheckRequest)
    case responseSave
    case consumeFeature
    case purchase(PurchaseRequest)
    case testStorePurchase
    case appStoreIntroEligibility(AppStoreIntroEligibilityRequest)
    case nux

    var path: String {
        switch self {
        case .responseSave:
            return "/responses/save"
        case .profile:
            return "/profile"
        case .event:
            return "/event"
        case .batch:
            return "/batch"
        case .checkFeature:
            return "/entitled"
        case .consumeFeature:
            return "/feature/consume"
        case .purchase, .testStorePurchase:
            return "/purchase"
        case .appStoreIntroEligibility:
            return "/app-store/intro-eligibility"
        case .nux:
            return "/nux"
        }
    }

    var method: HTTPMethod {
        switch self {
        case .responseSave, .profile, .event, .batch, .checkFeature, .purchase, .testStorePurchase, .appStoreIntroEligibility, .consumeFeature, .nux:
            return .POST
        }
    }

    var isProfile: Bool {
        if case .profile = self { return true }
        return false
    }
}

enum HTTPMethod: String {
    case POST = "POST"
}
