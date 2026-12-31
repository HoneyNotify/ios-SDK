#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation

public struct HoneyLiveGrant: Sendable {
    public let until: Int
    public let signature: String

    public init(until: Int, signature: String) {
        self.until = until
        self.signature = signature
    }
}

public enum HoneyLiveError: Error {
    case unavailable, unregistered, cancelled, incompatibleSchema, closed
    case rejected(Int)
}

@available(iOS 16.2, *)
@MainActor
public final class HoneyLive<Attributes: ActivityAttributes> {
    public typealias GrantProvider = (UUID, String) async throws -> HoneyLiveGrant
    private struct Snapshot: Decodable {
        let activity_type: String
        let schema_version: Int
        let status: String
        let attributes: Attributes
        let state: Attributes.ContentState
        let expires_at: Int
        let display_until: Int?
    }

    private let client: HoneyNotify
    private let grant: GrantProvider
    private let type: String
    private let version: Int
    private let storageKey: String
    private var observing: [UUID: Task<Void, Never>] = [:]
    private var pending = Set<UUID>()
    private var follows: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: storageKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: storageKey) }
    }

    public init(client: HoneyNotify, type: String, version: Int, grant: @escaping GrantProvider) {
        self.client = client
        self.type = type
        self.version = version
        self.grant = grant
        storageKey = "HoneyNotify.live.\(client.baseURL.absoluteString).\(type).\(version)"
    }

    public var supported: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    private func request(_ id: UUID, _ method: String, token: Data? = nil) async throws -> Data {
        guard let device = UserDefaults.standard.string(forKey: "HoneyNotify.deviceId") else {
            throw HoneyLiveError.unregistered
        }
        let proof = try await grant(id, device)
        try Task.checkCancellation()
        let suffix = method == "GET" ? "state" : "subscriptions/me"
        let path = "v1/live-activities/\(id.uuidString.lowercased())/\(suffix)"
        var request = URLRequest(url: client.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer " + client.clientKey, forHTTPHeaderField: "Authorization")
        request.setValue(device, forHTTPHeaderField: "X-Live-Device")
        request.setValue(String(proof.until), forHTTPHeaderField: "X-Live-Until")
        request.setValue(proof.signature, forHTTPHeaderField: "X-Live-Signature")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-ID")
        if method == "PUT" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let hex = token?.map { String(format: "%02x", $0) }.joined()
            request.httpBody = try JSONEncoder().encode(hex.map { ["update_token": $0] } ?? [:])
        }
        let (data, response) = try await client.session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw HoneyLiveError.rejected(code) }
        return data
    }

    private func snapshot(_ id: UUID) async throws -> Snapshot {
        let data = try await request(id, "GET")
        let value = try JSONDecoder().decode(Snapshot.self, from: data)
        guard value.activity_type == type, value.schema_version == version else {
            throw HoneyLiveError.incompatibleSchema
        }
        return value
    }

    @discardableResult
    public func follow(_ id: UUID) async throws -> Activity<Attributes> {
        guard supported else { throw HoneyLiveError.unavailable }
        guard follows[id.uuidString] != "", pending.insert(id).inserted else { throw HoneyLiveError.cancelled }
        defer { pending.remove(id) }
        if let existing = activity(id) {
            observe(existing, id)
            return existing
        }
        let value = try await snapshot(id)
        guard pending.contains(id) else { throw HoneyLiveError.cancelled }
        guard value.status == "active" else { throw HoneyLiveError.closed }
        let content = ActivityContent(state: value.state, staleDate: Date(timeIntervalSince1970: Double(value.expires_at)))
        let card = try Activity.request(attributes: value.attributes, content: content, pushType: .token)
        follows[id.uuidString] = card.id
        do {
            _ = try await request(id, "PUT", token: card.pushToken)
            guard pending.contains(id) else { throw HoneyLiveError.cancelled }
            observe(card, id)
            return card
        } catch {
            follows[id.uuidString] = ""
            await card.end(nil, dismissalPolicy: .immediate)
            if (try? await request(id, "DELETE")) != nil {
                follows.removeValue(forKey: id.uuidString)
            }
            throw error
        }
    }

    private func activity(_ id: UUID) -> Activity<Attributes>? {
        Activity<Attributes>.activities.first { $0.id == follows[id.uuidString] }
    }

    private func observe(_ card: Activity<Attributes>, _ id: UUID) {
        observing[id]?.cancel()
        observing[id] = Task { [weak self] in
            if let current = card.pushToken {
                await self?.register(current, id)
            }
            for await token in card.pushTokenUpdates {
                guard !Task.isCancelled, self != nil else { return }
                await self?.register(token, id)
            }
        }
    }

    private func register(_ token: Data, _ id: UUID) async {
        for delay in [1, 2, 4, 8, 16] {
            guard !Task.isCancelled, let card = activity(id), card.pushToken == token else { return }
            do {
                _ = try await request(id, "PUT", token: token)
                return
            } catch HoneyLiveError.rejected(409) {
                return
            } catch {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
            }
        }
    }

    /// Call at startup and on foreground entry for each registered attributes type.
    public func resume() async throws {
        var failure: Error?
        for key in follows.keys {
            guard let id = UUID(uuidString: key), !pending.contains(id) else { continue }
            do {
                guard let card = activity(id) else {
                    try await stop(id)
                    continue
                }
                let value = try await snapshot(id)
                guard activity(id)?.id == card.id else { continue }
                if value.status == "active" {
                    await card.update(ActivityContent(state: value.state,
                        staleDate: Date(timeIntervalSince1970: Double(value.expires_at))))
                    observe(card, id)
                } else {
                    let until = Date(timeIntervalSince1970: Double(value.display_until ?? value.expires_at))
                    await card.end(ActivityContent(state: value.state, staleDate: nil),
                                   dismissalPolicy: .after(until))
                    try await stop(id)
                }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }

    public func stop(_ id: UUID) async throws {
        guard pending.insert(id).inserted else { throw HoneyLiveError.cancelled }
        defer { pending.remove(id) }
        observing.removeValue(forKey: id)?.cancel()
        let card = activity(id)
        // Keep the tombstone until the server confirms removal on this or a later launch.
        follows[id.uuidString] = ""
        await card?.end(nil, dismissalPolicy: .immediate)
        _ = try await request(id, "DELETE")
        if follows[id.uuidString] == "" { follows.removeValue(forKey: id.uuidString) }
    }

    deinit {
        for task in observing.values { task.cancel() }
    }
}
#endif
