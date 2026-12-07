import Foundation

/// One request a Nux Experience's session makes of the server (`POST /nux`):
/// what kind it is, for which Experience and plan, whether the app is open,
/// and the bytes the session wrote for it (`nux_machine_report`,
/// `nux_machine_ask_if_current`, `nux_machine_call_ask`,
/// `nux_machine_call_arrival`; none for a `takeCopy`). It names no person: the
/// transport adds whose it is as it posts ([`NuxTransport`]).
package struct NuxRequest: Equatable, Sendable {
    /// The five kinds the person's object answers.
    package enum Kind: String, Equatable, Sendable {
        /// Whether the copy the device holds, or none, is current.
        case askIfCurrent = "ask_if_current"
        /// One item the device said, with its number.
        case report
        /// The copy the server holds for the device, or none.
        case takeCopy = "take_copy"
        /// What became of a send into a mutation the copy made at the server.
        case askAboutCall = "ask_about_call"
        /// A server-placed send into a mutation that this device's copy made.
        case callArrival = "call_arrival"
    }

    package let kind: Kind
    package let experienceId: String
    /// The SHA-256 of the plan the session runs, in hex.
    package let planSha256: String
    /// Whether the app is open as the request is made.
    package let open: Bool
    package let body: Data

    package init(kind: Kind, experienceId: String, planSha256: String, open: Bool, body: Data) {
        self.kind = kind
        self.experienceId = experienceId
        self.planSha256 = planSha256
        self.open = open
        self.body = body
    }
}

/// What the device does with the server's reply to one request: the one
/// place a reply's status and code become a step for the session
/// ([`NuxReply.init(_:)`]).
package enum NuxReply: Equatable, Sendable {
    /// The server answered: hand the bytes to the session.
    case answer(Data)
    /// Nothing was heard, or the server could not answer now (no connection,
    /// a timeout, the plan not yet handed over, a merge under way, the
    /// person's object unavailable): the session keeps everything, and the
    /// same request is made again at the next step, foreground or reconnect.
    /// Carries the code, for the log.
    case later(String)
    /// The person's record runs on another plan than the one the request
    /// names: the copy is not current. The device asks whether it is current
    /// at the next walk, and the answer lets it go.
    case notCurrent
    /// The server could not read this request: it cannot be heard as it is.
    /// Carries the code.
    case faulted(String)
    /// The server will not hear this device for this person at all (too many
    /// installs, the key refused, the customer deleted): nothing more is
    /// sent for her this launch. Carries the code.
    case refused(String)

    /// The reply to one `POST /nux`, or the error that kept one from
    /// arriving, as the device acts on it. The table is ingest's and the
    /// person object's (`apps/nuxie-ingest/src/routes/nux.rs`,
    /// `apps/nuxie-person-authority/src/phone.rs`):
    ///
    /// | status | code | step |
    /// | --- | --- | --- |
    /// | 200 | `{ "body": "<base64>" }` | `answer` |
    /// | 200 | anything else | `later` |
    /// | 400, 413 | any | `faulted` |
    /// | 401 | `authentication_failed` | `refused` |
    /// | 404 | `nux.plan_unknown` (or any) | `later` |
    /// | 409 | `nux.other_version` | `notCurrent` |
    /// | 409 | `nux.too_many_installs` | `refused` |
    /// | 409 | `merge_in_progress` (or any other) | `later` |
    /// | 410 | `customer_deleted` | `refused` |
    /// | 429, 5xx | any | `later` |
    /// | other 4xx | any | `faulted` |
    /// | no reply | the error | `later` |
    package init(_ result: Result<NuxHTTPReply, any Error>) {
        let reply: NuxHTTPReply
        switch result {
        case .success(let heard): reply = heard
        case .failure(let error): self = .later(Self.code(of: error)); return
        }
        let code = reply.code ?? "status_\(reply.status)"
        switch reply.status {
        case 200:
            if let body = reply.answerBody { self = .answer(body) } else { self = .later("nux.malformed") }
        case 400, 413:
            self = .faulted(code)
        case 401, 410:
            self = .refused(code)
        case 409 where reply.code == "nux.other_version":
            self = .notCurrent
        case 409 where reply.code == "nux.too_many_installs":
            self = .refused(code)
        case 404, 409, 429, 500...599:
            self = .later(code)
        default:
            self = .faulted(code)
        }
    }

    private static func code(of error: any Error) -> String {
        switch error {
        case NuxieNetworkError.timeout: return "timeout"
        case let error as URLError: return "url_\(error.code.rawValue)"
        default: return "unreachable"
        }
    }
}

/// A reply to `POST /nux` as it arrived: its status and body.
package struct NuxHTTPReply: Equatable, Sendable {
    package let status: Int
    package let data: Data

    package init(status: Int, data: Data) {
        self.status = status
        self.data = data
    }

    /// The refusal's code, `{ "status": "error", "code": "..." }`.
    var code: String? {
        struct Refusal: Decodable { let code: String }
        return (try? JSONDecoder().decode(Refusal.self, from: data))?.code
    }

    /// The answer's bytes, `{ "body": "<base64>" }`.
    var answerBody: Data? {
        struct Answer: Decodable { let body: String }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
        return Data(base64Encoded: answer.body)
    }
}

/// How a Nux Experience's session reaches the server.
package protocol NuxTransport: Sendable {
    /// Post `request` for `person`, the person on the device its session runs
    /// for ([`NuxExperienceRunner.personIs(_:)`]), and say what the device
    /// does with the reply. It is posted only while she is still here, under
    /// her distinct ID as it is posted; a request for anyone else is
    /// `refused` without being sent.
    func post(_ request: NuxRequest, for person: UInt64) async -> NuxReply
}

/// The SDK's own transport: `POST /nux` on the SDK's API, with this install's
/// id ([`NuxInstall`]).
struct NuxieNuxTransport: NuxTransport {
    let api: any NuxRequesting
    let identity: IdentityServiceProtocol
    let installId: UUID

    func post(_ request: NuxRequest, for person: UInt64) async -> NuxReply {
        let (distinctId, here) = identity.distinctIdAndPerson()
        guard here == person else {
            LogInfo("Nux: \(request.kind.rawValue) for \(request.experienceId) not sent: its person is no longer here")
            return .refused("nux.person_gone")
        }
        let body = NuxRequestBody(distinctId: distinctId, installId: NuxInstall.wire(installId), request: request)
        let reply = NuxReply(await Result { try await api.nux(body) })
        if case .answer = reply { return reply }
        LogInfo("Nux: \(request.kind.rawValue) for \(request.experienceId): \(String(describing: reply))")
        return reply
    }
}

/// The JSON body of `POST /nux`, as ingest documents it
/// (`apps/nuxie-ingest/src/routes/nux.rs`), but for `apiKey`, which the API
/// adds as it does for every route.
struct NuxRequestBody: Encodable, Equatable, Sendable {
    let distinctId: String
    let installId: String
    let experienceId: String
    let planSha256: String
    let kind: String
    let open: Bool
    /// The request's bytes, in base64.
    let body: String

    init(distinctId: String, installId: String, request: NuxRequest) {
        self.distinctId = distinctId
        self.installId = installId
        experienceId = request.experienceId
        planSha256 = request.planSha256
        kind = request.kind.rawValue
        open = request.open
        body = request.body.base64EncodedString()
    }

    enum CodingKeys: String, CodingKey {
        case distinctId = "distinct_id"
        case installId, experienceId, planSha256, kind, open, body
    }
}

extension Result where Failure == any Error {
    /// The outcome of `body`.
    fileprivate init(_ body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}
