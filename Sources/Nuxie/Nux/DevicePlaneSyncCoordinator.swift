import Foundation

/// Persisted state for `DevicePlaneSyncCoordinator` so monotonic item numbers,
/// unacked sync items, and published/facts revisions survive app restarts.
package struct DeviceSyncPersistedState: Codable, Equatable, Sendable {
    package var distinctId: String
    package var nextNumber: Int64
    package var pendingItems: [DeviceSyncItem]
    package var publishedTag: String?
    package var countedEvents: [String]
    package var factsRevision: Int64?
    package var personRevision: Int64?

    package init(
        distinctId: String,
        nextNumber: Int64 = 1,
        pendingItems: [DeviceSyncItem] = [],
        publishedTag: String? = nil,
        countedEvents: [String] = [],
        factsRevision: Int64? = nil,
        personRevision: Int64? = nil
    ) {
        self.distinctId = distinctId
        self.nextNumber = nextNumber
        self.pendingItems = pendingItems
        self.publishedTag = publishedTag
        self.countedEvents = countedEvents
        self.factsRevision = factsRevision
        self.personRevision = personRevision
    }
}

/// Outcome of routing one tracked event across Edge `POST /v1/events` and
/// Device `POST /v1/sync`.
package enum DeviceTrackedEventRoute: Equatable, Sendable {
    /// Sent only to Edge `POST /v1/events` (no Postgres write).
    case edgeOnly
    /// Sent to Edge `POST /v1/events` AND queued as `kind: "event"` with
    /// `edge_sent: true` because the event name is in `counted_events`.
    case edgeAndCountedSync(itemNumber: Int64)
    /// Sent to Edge `POST /v1/events` AND queued as `kind: "set"` because the
    /// event sets person properties (`$set`/`$set_once`) without being counted.
    case edgeAndPropertySync(itemNumber: Int64)
}

/// Coordinates device-plane sync state, monotonic item numbering, durable
/// persistence, and the `counted_events` reconciliation rule between
/// Cloudflare Edge (`POST /v1/events`, `GET /v1/published`) and the regional
/// Rust device service (`POST /v1/sync`, `GET /v1/wait`, `POST /v1/purchase`,
/// `POST /v1/spend`, `POST /v1/call`).
package actor DevicePlaneSyncCoordinator {
    private let client: DevicePlaneClient
    private let storageFile: URL?
    private var state: DeviceSyncPersistedState
    private var pendingEdgeEvents: [DevicePlaneEventPayload] = []
    private var latestPublished: DevicePublishedList?
    private var latestFacts: DeviceFacts?
    private var latestRecords: [DeviceSyncRecord] = []

    package init(
        client: DevicePlaneClient,
        initialDistinctId: String,
        storageDirectory: URL? = nil
    ) {
        self.client = client
        let file = storageDirectory?.appendingPathComponent("device_sync_state.json", isDirectory: false)
        self.storageFile = file
        if let file,
           let data = try? Data(contentsOf: file),
           let loaded = try? JSONDecoder().decode(DeviceSyncPersistedState.self, from: data),
           loaded.nextNumber >= 1 {
            self.state = loaded
        } else {
            self.state = DeviceSyncPersistedState(distinctId: initialDistinctId)
        }
    }

    package func snapshot() -> DeviceSyncPersistedState {
        state
    }

    package func currentPublished() -> DevicePublishedList? {
        latestPublished
    }

    package func currentFacts() -> DeviceFacts? {
        latestFacts
    }

    package func currentRecords() -> [DeviceSyncRecord] {
        latestRecords
    }

    package func queuedEdgeEvents() -> [DevicePlaneEventPayload] {
        pendingEdgeEvents
    }

    // MARK: - Event Routing (Edge POST /v1/events + counted_events reconciliation)

    /// Records a tracked event following the Edge + Device split:
    /// 1. Every event is queued for Cloudflare Edge `POST /v1/events` -> Tinybird.
    /// 2. If `name` is in the active `counted_events` list, also queues a
    ///    numbered `kind: "event"` item with `edge_sent: true` so `nuxie-device`
    ///    updates counts and properties without writing to `device_events`.
    /// 3. Else if `properties` carries `$set` or `$set_once`, also queues a
    ///    numbered `kind: "set"` item so `nuxie-device` updates `device_facts`
    ///    without writing to `device_events`.
    /// 4. Otherwise sends to Edge only (zero Postgres writes).
    @discardableResult
    package func recordTrackedEvent(
        name: String,
        at: Date,
        properties: [String: DeviceJSONValue] = [:],
        uuid: UUID = UUID()
    ) -> DeviceTrackedEventRoute {
        let timestamp = Self.formatRFC3339(at)
        pendingEdgeEvents.append(
            DevicePlaneEventPayload(
                event: name,
                distinctId: state.distinctId,
                properties: properties.isEmpty ? nil : properties,
                timestamp: timestamp,
                uuid: uuid.uuidString.lowercased()
            )
        )

        let isCounted = state.countedEvents.contains(name)
        let setMap = Self.objectValue(properties["$set"])
        let setOnceMap = Self.objectValue(properties["$set_once"])

        if isCounted {
            let number = allocateNumber()
            state.pendingItems.append(
                .event(n: number, name: name, at: timestamp, properties: properties, edgeSent: true)
            )
            persist()
            return .edgeAndCountedSync(itemNumber: number)
        }

        if !setMap.isEmpty || !setOnceMap.isEmpty {
            let number = allocateNumber()
            state.pendingItems.append(
                .set(n: number, set: setMap, setOnce: setOnceMap)
            )
            persist()
            return .edgeAndPropertySync(itemNumber: number)
        }

        return .edgeOnly
    }

    /// Flushes queued raw analytics events to Cloudflare Edge `POST /v1/events`.
    @discardableResult
    package func flushEdgeEvents(compress: Bool = true) async throws -> DevicePlaneEventsResponse {
        guard !pendingEdgeEvents.isEmpty else {
            return DevicePlaneEventsResponse(status: "ok", accepted: 0)
        }
        let batch = pendingEdgeEvents
        let response = try await client.sendEvents(batch, compress: compress)
        pendingEdgeEvents.removeFirst(min(batch.count, pendingEdgeEvents.count))
        return response
    }

    // MARK: - Identity & Nux Items

    @discardableResult
    package func enqueueIdentify(_ userId: String) -> Int64 {
        let number = allocateNumber()
        state.distinctId = userId
        state.pendingItems.append(.identify(n: number, id: userId))
        persist()
        return number
    }

    @discardableResult
    package func enqueueReset(freshAnonymousId: String) -> Int64 {
        let number = allocateNumber()
        state.distinctId = freshAnonymousId
        state.pendingItems.append(.reset(n: number, id: freshAnonymousId))
        persist()
        return number
    }

    @discardableResult
    package func enqueueNuxItem(
        kind: DeviceNuxItemKind,
        experience: String? = nil,
        plan: String? = nil,
        said: Data
    ) -> Int64 {
        let number = allocateNumber()
        state.pendingItems.append(
            .nux(n: number, kind: kind, experience: experience, plan: plan, saidHex: Self.hex(said))
        )
        persist()
        return number
    }

    // MARK: - Published List (Edge GET /v1/published)

    @discardableResult
    package func refreshPublished() async throws -> DevicePublishedFetchResult {
        let result = try await client.fetchPublished(ifNoneMatch: state.publishedTag)
        if case .updated(let list) = result {
            applyPublished(list)
            persist()
        }
        return result
    }

    // MARK: - Sync (POST /v1/sync)

    @discardableResult
    package func syncNow(
        open: Bool,
        have: [DeviceHeldCopy] = []
    ) async throws -> DeviceSyncResponse {
        let request = DeviceSyncRequest(
            key: client.apiKey,
            install: client.installId.uuidString.lowercased(),
            person: DeviceSyncPerson(id: state.distinctId),
            items: state.pendingItems,
            open: open,
            have: have,
            published: state.publishedTag,
            facts: state.factsRevision,
            revision: state.personRevision
        )

        let response: DeviceSyncResponse
        do {
            response = try await client.sync(request)
        } catch DevicePlaneError.moved {
            // `DevicePlaneClient` updated `activeBaseURL` from the 421 `home`.
            // Retry once directly against the new region.
            response = try await client.sync(request)
        } catch DevicePlaneError.conflict(let message, let taken) {
            if let taken {
                state.pendingItems.removeAll { $0.number <= taken }
                if state.nextNumber <= taken {
                    state.nextNumber = taken + 1
                }
                persist()
            }
            throw DevicePlaneError.conflict(message, taken: taken)
        }

        state.distinctId = response.id
        state.personRevision = response.revision
        state.pendingItems.removeAll { $0.number <= response.taken }
        if state.nextNumber <= response.taken {
            state.nextNumber = response.taken + 1
        }
        if let published = response.published {
            applyPublished(published)
        }
        if let facts = response.facts {
            state.factsRevision = facts.revision
            latestFacts = facts
        }
        if let records = response.records {
            latestRecords = records
        }
        persist()
        return response
    }

    // MARK: - Wait, Purchase, Spend, Call

    package func waitForChange() async throws -> Bool {
        guard let revision = state.personRevision else {
            return true
        }
        do {
            return try await client.wait(revision: revision).changed
        } catch DevicePlaneError.moved {
            return try await client.wait(revision: revision).changed
        }
    }

    package func submitApplePurchase(
        transactionJwt: String,
        reason: DevicePurchaseReason
    ) async throws -> DevicePurchaseResponse {
        let request = DeviceApplePurchaseRequest(
            key: client.apiKey,
            install: client.installId.uuidString.lowercased(),
            transactionJwt: transactionJwt,
            reason: reason,
            facts: state.factsRevision
        )
        let response: DevicePurchaseResponse
        do {
            response = try await client.purchase(request)
        } catch DevicePlaneError.moved {
            response = try await client.purchase(request)
        }
        if let facts = response.facts {
            state.factsRevision = facts.revision
            latestFacts = facts
            persist()
        }
        return response
    }

    package func spendFeature(
        feature: String,
        amount: Int64,
        operation: String
    ) async throws -> DeviceSpendResponse {
        let request = DeviceSpendRequest(
            key: client.apiKey,
            install: client.installId.uuidString.lowercased(),
            feature: feature,
            amount: amount,
            operation: operation,
            facts: state.factsRevision
        )
        let response: DeviceSpendResponse
        do {
            response = try await client.spend(request)
        } catch DevicePlaneError.moved {
            response = try await client.spend(request)
        }
        if let facts = response.facts {
            state.factsRevision = facts.revision
            latestFacts = facts
            persist()
        }
        return response
    }

    package func sendServerCall(
        experience: String,
        call: DeviceCallId,
        send: String,
        arguments: [String: DeviceJSONValue]
    ) async throws -> DeviceCallResponse {
        let request = DeviceCallRequest(
            key: client.apiKey,
            install: client.installId.uuidString.lowercased(),
            experience: experience,
            call: call,
            send: send,
            arguments: arguments
        )
        do {
            return try await client.call(request)
        } catch DevicePlaneError.moved {
            return try await client.call(request)
        }
    }

    // MARK: - Helpers

    private func allocateNumber() -> Int64 {
        let number = state.nextNumber
        state.nextNumber += 1
        return number
    }

    private func applyPublished(_ list: DevicePublishedList) {
        state.publishedTag = list.tag
        state.countedEvents = list.countedEvents
        latestPublished = list
    }

    private func persist() {
        guard let storageFile else { return }
        do {
            try FileManager.default.createDirectory(
                at: storageFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(state)
            try data.write(to: storageFile, options: .atomic)
        } catch {
            LogError("DevicePlane: failed to persist sync state: \(error)")
        }
    }

    private static func objectValue(_ value: DeviceJSONValue?) -> [String: DeviceJSONValue] {
        if case .object(let dict) = value {
            return dict
        }
        return [:]
    }

    private static func formatRFC3339(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
