import CryptoKit
@testable import FestappLive
@testable import FestappLiveCore
import os
import Foundation
import XCTest

@MainActor
final class FestappAPITests: XCTestCase {
    func testAuthorizationBindsTheBrowserCallbackAndUsesPKCE() throws {
        let attempt = WidgetAuthorization()
        let redirect = URL(string: "http://127.0.0.1:49153/callback")!
        let url = attempt.authorizationURL(redirect: redirect)
        let params = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value!) })
        let digest = Data(SHA256.hash(data: Data(attempt.verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")

        XCTAssertEqual(url.host, "mcp.vstupenky.online")
        XCTAssertEqual(params["client_id"], "festapp-live-widget")
        XCTAssertEqual(params["redirect_uri"], redirect.absoluteString)
        XCTAssertEqual(params["code_challenge"], digest)
        XCTAssertEqual(params["code_challenge_method"], "S256")
        XCTAssertEqual(params["scope"], "openid offline_access festapp:ticket-layouts:read festapp:people:read festapp:forms:read festapp:orders:read festapp:order-contacts:read festapp:participant-data:read")
        XCTAssertNotEqual(attempt.state, attempt.verifier)
        XCTAssertNil(attempt.parseCallback(target: "/callback?state=wrong&iss=https://mcp.vstupenky.online&code=ok"))
        XCTAssertNil(attempt.parseCallback(target: "/callback?state=\(attempt.state)&iss=https://elsewhere.invalid&code=ok"))
        XCTAssertNil(attempt.parseCallback(target: "/callback?state=\(attempt.state)&state=\(attempt.state)&iss=https://mcp.vstupenky.online&code=ok"))
        XCTAssertEqual(try attempt.parseCallback(target: "/callback?state=\(attempt.state)&iss=https://mcp.vstupenky.online&code=ok")?.get(), "ok")
        XCTAssertEqual(attempt.parseCallback(target: "/callback?state=\(attempt.state)&iss=https://mcp.vstupenky.online&error=access_denied"), .failure(.cancelled))
    }

    func testConsentLimitsReadsToDiscoveredOccasionsAndNamesRequireOptIn() async throws {
        let api = makeAPI()
        try await exchange(api)
        let occasion = try await api.connectedOccasion()
        XCTAssertEqual(occasion.id, 42)
        do {
            _ = try await api.participants(for: 999, nameStyle: .hidden)
            XCTFail("An occasion outside the discovered access must fail before any roster request")
        } catch { XCTAssertEqual(error as? FestappFailure, .permission) }
        let anonymous = try await api.participants(for: 42, nameStyle: .hidden)
        let visible = try await api.participants(for: 42, nameStyle: .fullName)
        let given = try await api.participants(for: 42, nameStyle: .givenName)
        let initials = try await api.participants(for: 42, nameStyle: .initials)
        XCTAssertEqual(anonymous.map(\.id), [MCPStub.participantID])
        XCTAssertNil(anonymous.first?.name)
        XCTAssertEqual(visible.first?.name, "Eliška Veselá")
        XCTAssertEqual(given.first?.name, "Eliška")
        XCTAssertEqual(initials.first?.name, "E. V.")
    }

    func testInvalidEventGrantsPreventAllEventReads() async throws {
        for transport in [EmptyGrantMCPStub.self, MultipleEventsMCPStub.self] as [MCPStub.Type] {
            let api = makeAPI(transport)
            try await exchange(api)
            do {
                _ = try await api.connectedOccasion()
                XCTFail("The grant must contain one event")
            } catch { XCTAssertEqual(error as? FestappFailure, .permission) }
            do {
                _ = try await api.participants(for: 42)
                XCTFail("The roster must stay inaccessible after a rejected grant")
            } catch { XCTAssertEqual(error as? FestappFailure, .permission) }
        }
    }

    func testRefreshAfterUnauthorizedReadAndExplicitRevocation() async throws {
        let api = makeAPI(RefreshMCPStub.self)
        try await exchange(api)
        _ = try await api.connectedOccasion()
        let roster = try await api.participants(for: 42, nameStyle: .hidden)
        let credential = await api.refreshCredential()
        XCTAssertEqual(roster.count, 1)
        XCTAssertEqual(credential, "rotated-refresh")
        try await api.revoke()
        let revoked = await api.refreshCredential()
        XCTAssertNil(revoked)
    }

    func testRestorationUsesOnlyTheSavedCredentialAndReturnsTheRotatedValue() async throws {
        let api = makeAPI(RefreshMCPStub.self)
        try await api.restore(refreshToken: "fixture-refresh")
        let credential = await api.refreshCredential()
        XCTAssertEqual(credential, "rotated-refresh")
    }

    func testUnregisteredClientHasAnActionableError() async throws {
        let api = makeAPI(UnregisteredMCPStub.self)
        do {
            try await exchange(api)
            XCTFail("An issuer must recognize the widget client before issuing a token")
        } catch { XCTAssertEqual(error as? FestappFailure, .unregisteredClient) }
    }

    func testOmittingPeoplePermissionFailsClosed() async throws {
        do {
            try await exchange(makeAPI(BaseOnlyMCPStub.self))
            XCTFail("The widget needs explicit people-read consent")
        } catch { XCTAssertEqual(error as? FestappFailure, .permission) }
    }

    func testReadsTheNextPageUsingTheLastParticipantAsCursor() async throws {
        let api = makeAPI(PaginatedMCPStub.self)
        try await exchange(api)
        _ = try await api.connectedOccasion()
        let participants = try await api.participants(for: 42, nameStyle: .hidden)
        XCTAssertEqual(participants.count, 101)
        XCTAssertEqual(Set(participants.map(\.id)).count, 101)
    }

    func testReadsAuthoritativeFormCapacityAndSelectedProductWithoutBuyerData() async throws {
        let api = makeAPI()
        try await exchange(api)
        _ = try await api.connectedOccasion()
        let forms = try await api.registrationForms(for: 42)
        XCTAssertEqual(forms.first?.capacity, RegistrationCapacity(limit: 40, occupiedPeople: 23, remainingPublic: 12))
        XCTAssertEqual(forms.first?.capacity?.effectiveTarget(34), 34)
        XCTAssertEqual(forms.first?.capacity?.effectiveTarget(60), 40)
        let products = try await api.registrationProducts(for: 42)
        XCTAssertEqual(products.first?.title, "Bezplatný workshop")
        let checkout = try await api.registrations(for: 42)
        XCTAssertTrue(checkout.hasTickets)
        XCTAssertEqual(checkout.selectionIDs, [101, 105, 107])
        let selections = try await api.registrations(for: 42, productID: 8, nameStyle: .givenName)
        XCTAssertTrue(selections.hasTickets)
        XCTAssertEqual(selections.selectionIDs, [101, 105, 107])
        XCTAssertEqual(selections.selections.filter(\.selectedProduct).map(\.id), [101])
        XCTAssertEqual(selections.selections.first?.displayName, "Eliška")
        XCTAssertNil(selections.selections[1].displayName)
        XCTAssertTrue(checkout.selections.allSatisfy { $0.displayName == nil })
    }

    func testRegistrationRevisionBaselineHeartbeatAndChange() async throws {
        let api = makeAPI()
        try await exchange(api)
        _ = try await api.connectedOccasion()
        let baseline = try await api.registrationRevision(for: 42)
        let heartbeat = try await api.registrationRevision(for: 42, after: baseline)
        let changed = try await api.registrationRevision(for: 42, after: String(repeating: "b", count: 64))
        XCTAssertEqual(baseline, String(repeating: "a", count: 64))
        XCTAssertEqual(heartbeat, baseline)
        XCTAssertEqual(changed, baseline)
    }

    func testMonitorQueuesRegistrationsFromOneSnapshotWithoutDuplicates() async throws {
        let suite = "net.festapp.live-widget.test." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences.set(ParticipantNameStyle.givenName.rawValue, forKey: "participantNameStyle")
        let model = LiveModel(settings: preferences, store: ConnectionStore(service: suite),
                              celebrationDuration: .milliseconds(500))
        let api = makeAPI(MonitorMCPStub.self)
        try await api.restore(refreshToken: "fixture-refresh")
        let occasion = try await api.connectedOccasion()
        MonitorMCPStub.trace.withLock { $0 = [] }
        model.track(occasion, api: api)
        defer { model.disconnect(); preferences.removePersistentDomain(forName: suite) }

        try await waitUntil { MonitorMCPStub.trace.withLock { $0.count >= 3 } }
        XCTAssertEqual(MonitorMCPStub.trace.withLock { Array($0.prefix(3)) }, ["revision", "snapshot", "revision"])
        XCTAssertNil(model.celebration)
        XCTAssertEqual(model.checkoutCount, 3)

        // Wake or a settings change interrupts the heartbeat and loads both new tickets.
        model.refresh()
        try await waitUntil { model.checkoutCount == 5 }
        let first = try XCTUnwrap(model.celebration)
        XCTAssertEqual(first.name, "Anna")
        XCTAssertEqual(first.ordinalLabel, "4. vstupenka")
        XCTAssertEqual(first.headline, "Byla objednána nová vstupenka")
        let updated = model.checkoutLastUpdate
        model.refresh()
        try await waitUntil { model.checkoutLastUpdate != updated }
        XCTAssertEqual(model.celebration?.id, first.id)

        try await waitUntil { model.celebration?.name == "Petr" }
        XCTAssertEqual(model.celebration?.ordinalLabel, "5. vstupenka")
        XCTAssertNotEqual(model.celebration?.id, first.id)
        try await waitUntil { model.celebration == nil }
        let finalUpdate = model.checkoutLastUpdate
        model.refresh()
        try await waitUntil { model.checkoutLastUpdate != finalUpdate }
        XCTAssertNil(model.celebration)
    }

    func testChangingNameVisibilityClearsQueuedDemoNames() async throws {
        let suite = "net.festapp.live-widget.test." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = LiveModel(settings: preferences, celebrationDuration: .milliseconds(250))
        model.startDemo()
        model.nameStyle = .givenName
        model.addDemoParticipant()
        model.addDemoParticipant()
        let first = try XCTUnwrap(model.celebration)
        XCTAssertEqual(first.name, "Eliška")
        XCTAssertEqual(first.ordinalLabel, "25. účastník")
        model.nameStyle = .hidden
        XCTAssertNil(model.celebration?.name)
        try await waitUntil { model.celebration.map { $0.id != first.id } ?? false }
        XCTAssertEqual(model.celebration?.ordinalLabel, "26. účastník")
        XCTAssertNil(model.celebration?.name)
    }

    func testOwnCelebrationNoteIsOptInAndLocal() throws {
        let suite = "net.festapp.live-widget.test." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = LiveModel(settings: preferences)
        model.celebrationNote = "  Těšíme se na vás!  "
        XCTAssertNil(model.visibleCelebrationNote)
        model.showCelebrationNote = true
        XCTAssertEqual(model.visibleCelebrationNote, "Těšíme se na vás!")
        XCTAssertEqual(LiveModel(settings: preferences).visibleCelebrationNote, "Těšíme se na vás!")
        model.celebrationNote = String(repeating: "a", count: 160)
        XCTAssertEqual(model.visibleCelebrationNote?.count, 120)
        model.showCelebrationNote = false
        XCTAssertNil(model.visibleCelebrationNote)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            if ContinuousClock.now >= end { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testInvalidRevisionResponsesAllowOrdinarySnapshotsToRecover() async throws {
        for transport in [MalformedRevisionStub.self, WrongRevisionOccasionStub.self, LegacyRevisionStub.self] as [MCPStub.Type] {
            let api = makeAPI(transport)
            try await exchange(api)
            _ = try await api.connectedOccasion()
            do {
                _ = try await api.registrationRevision(for: 42)
                XCTFail("Invalid watch result accepted")
            } catch { XCTAssertEqual(error as? FestappFailure, .invalidResponse) }
            let snapshot = try await api.registrations(for: 42)
            XCTAssertEqual(snapshot.selectionIDs, [101, 105, 107])
        }
    }

    func testCapacityPermissionDoesNotRemoveAccessToTheRoster() async throws {
        let api = makeAPI(DeniedFormMCPStub.self)
        try await exchange(api)
        _ = try await api.connectedOccasion()
        do {
            _ = try await api.registrationForms(for: 42)
            XCTFail("The form permission is separate from the participant permission")
        } catch { XCTAssertEqual(error as? FestappFailure, .permission) }
        let participants = try await api.participants(for: 42, nameStyle: .hidden)
        XCTAssertEqual(participants.count, 1)
    }

    func testRateLimitDoesNotLookLikeARevokedConnection() async throws {
        let api = makeAPI(RateLimitedFormMCPStub.self)
        try await exchange(api)
        _ = try await api.connectedOccasion()
        do {
            _ = try await api.registrationForms(for: 42)
            XCTFail("Rate limit must defer the next request")
        } catch { XCTAssertEqual(error as? FestappFailure, .rateLimited(seconds: 45)) }
        let credential = await api.refreshCredential()
        XCTAssertEqual(credential, "fixture-refresh")
    }

    private func makeAPI(_ transport: MCPStub.Type = MCPStub.self) -> FestappAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [transport]
        return FestappAPI(urlSession: URLSession(configuration: config))
    }

    private func exchange(_ api: FestappAPI) async throws {
        try await api.exchange(WidgetAuthorization(), code: "fixture-code",
                               redirect: URL(string: "http://127.0.0.1:49153/callback")!)
    }
}

private class MCPStub: URLProtocol, @unchecked Sendable {
    static let participantID = "FC0E10E0-2B62-4AEB-9B22-88414DF06E23"
    var refresh: Bool { false }
    var unregistered: Bool { false }
    var baseOnly: Bool { false }
    var paginated: Bool { false }
    var watchResponse: [String: Any] { ["occasionId": 42, "revision": String(repeating: "a", count: 64)] }
    var extraRegistrations: [[String: Any]] { [] }
    var deniedForm: Bool { false }
    var occasionIDs: [Int] { [42] }
    var rateLimitedForm: Bool { false }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let body = request.httpBody ?? request.httpBodyStream.flatMap(read) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        XCTAssertEqual(url.host, "mcp.vstupenky.online")
        XCTAssertEqual(request.httpMethod, "POST")
        switch url.path {
        case "/token", "/token/revocation":
            let query = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems ?? []
            let fields = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(fields["client_id"], "festapp-live-widget")
            if url.path == "/token/revocation" {
                XCTAssertEqual(fields["token_type_hint"], "refresh_token")
                XCTAssertEqual(fields["token"], "rotated-refresh")
                reply(status: 200, body: Data())
                return
            }
            XCTAssertEqual(fields["resource"], "https://mcp.vstupenky.online/mcp")
            let renewing = fields["grant_type"] == "refresh_token"
            if renewing {
                XCTAssertEqual(fields["refresh_token"], "fixture-refresh")
            } else {
                XCTAssertEqual(fields["grant_type"], "authorization_code")
                XCTAssertEqual(fields["code"], "fixture-code")
                XCTAssertEqual(fields["redirect_uri"], "http://127.0.0.1:49153/callback")
                XCTAssertEqual(fields["code_verifier"]?.count, 43)
            }
            if unregistered { return reply(status: 400, body: Data(#"{"error":"invalid_client"}"#.utf8)) }
            let name = renewing ? "rotated" : "fixture"
            let scope = baseOnly ? "festapp:ticket-layouts:read" : "festapp:ticket-layouts:read festapp:people:read festapp:forms:read festapp:orders:read"
            reply(status: 200, body: Data(#"{"access_token":"\#(name)-access","refresh_token":"\#(name)-refresh","expires_in":300,"token_type":"Bearer","scope":"\#(scope)"}"#.utf8))
        case "/mcp":
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
            let params = json?["params"] as? [String: Any]
            let name = request.value(forHTTPHeaderField: "Mcp-Name")
            XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2026-07-28")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Method"), "tools/call")
            XCTAssertEqual(params?["name"] as? String, name)
            let arguments = params?["arguments"] as? [String: Any]
            let id = json?["id"] as? String ?? ""
            let result: [String: Any]
            if name == "festapp_access_inspect" {
                result = ["occasions": occasionIDs.map { ["id": $0, "title": "Jarní slavnost"] }]
            } else if name == "festapp_forms_list" {
                if deniedForm { return reply(status: 403, body: Data()) }
                if rateLimitedForm { return reply(status: 429, body: Data(), extraHeaders: ["Retry-After": "45"]) }
                XCTAssertEqual(arguments?["occasionId"] as? Int, 42)
                result = ["occasionId": 42, "forms": [["id": 5, "title": "Přihlášky", "registrationMode": "regular",
                    "capacity": ["limit": 40, "occupiedPeople": 23, "remainingPublic": 12]]], "nextCursor": NSNull()]
            } else if name == "festapp_orders_registration_products", let watch = arguments?["watch"] as? [String: String] {
                XCTAssertEqual(arguments?["occasionId"] as? Int, 42)
                XCTAssertEqual(arguments?.count, 2)
                XCTAssertTrue(watch.isEmpty || watch.keys.sorted() == ["revision"])
                result = watchResponse
            } else if name == "festapp_orders_registration_products" {
                XCTAssertEqual(arguments?["occasionId"] as? Int, 42)
                let selected = arguments?["productId"] as? Int
                let registration = arguments?["registrations"] as? Bool == true
                if let selected { XCTAssertEqual(selected, 8) }
                let style = arguments?["nameStyle"] as? String
                var exact: [String: Any] = ["id": 101, "selectedProduct": selected != nil]
                if style == "givenName" { exact["displayName"] = "Eliška" }
                let purchases: [[String: Any]] = [exact, ["id": 105, "selectedProduct": false], ["id": 107, "selectedProduct": false]]
                result = ["occasionId": 42, "hasTickets": true,
                    "products": registration ? [] : [["id": 8, "title": "Bezplatný workshop"]],
                    "selections": registration ? purchases + extraRegistrations : [], "nextCursor": NSNull()]
            } else {
                XCTAssertEqual(name, "festapp_profiles_list")
                XCTAssertEqual(arguments?["occasionId"] as? Int, 42)
                XCTAssertEqual(arguments?["limit"] as? Int, 100)
                if refresh && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access" {
                    return reply(status: 401, body: Data())
                }
                if paginated, arguments?["after"] == nil {
                    result = ["items": (1...100).map { ["userId": String(format: "00000000-0000-4000-8000-%012d", $0)] }]
                } else {
                    if paginated { XCTAssertEqual(arguments?["after"] as? String, "00000000-0000-4000-8000-000000000100") }
                    result = ["items": [["userId": Self.participantID, "name": " Eliška ", "surname": "Veselá"]]]
                }
            }
            let envelope: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["structuredContent": ["ok": true, "data": result]]]
            let output = try! JSONSerialization.data(withJSONObject: envelope)
            reply(status: 200, body: Data("event: message\r\ndata: ".utf8) + output + Data("\r\n\r\n".utf8), type: "text/event-stream")
        default:
            XCTFail("Unexpected request path \(url.path)")
            reply(status: 404, body: Data())
        }
    }

    private func reply(status: Int, body: Data, type: String = "application/json", extraHeaders: [String: String] = [:]) {
        var headers = extraHeaders
        headers["Content-Type"] = type
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1024)
        var data = Data()
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { return data }
            if count < 0 { return nil }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
private final class RefreshMCPStub: MCPStub, @unchecked Sendable {
    override var refresh: Bool { true }
}
private final class UnregisteredMCPStub: MCPStub, @unchecked Sendable {
    override var unregistered: Bool { true }
}
private final class BaseOnlyMCPStub: MCPStub, @unchecked Sendable {
    override var baseOnly: Bool { true }
}
private final class PaginatedMCPStub: MCPStub, @unchecked Sendable {
    override var paginated: Bool { true }
}
private final class DeniedFormMCPStub: MCPStub, @unchecked Sendable {
    override var deniedForm: Bool { true }
}
private final class RateLimitedFormMCPStub: MCPStub, @unchecked Sendable {
    override var rateLimitedForm: Bool { true }
}

private final class EmptyGrantMCPStub: MCPStub, @unchecked Sendable {
    override var occasionIDs: [Int] { [] }
}

private final class MultipleEventsMCPStub: MCPStub, @unchecked Sendable {
    override var occasionIDs: [Int] { [42, 43] }
}


private final class MalformedRevisionStub: MCPStub, @unchecked Sendable {
    override var watchResponse: [String: Any] { ["occasionId": 42, "revision": String(repeating: "A", count: 64)] }
}

private final class WrongRevisionOccasionStub: MCPStub, @unchecked Sendable {
    override var watchResponse: [String: Any] { ["occasionId": 1, "revision": String(repeating: "a", count: 64)] }
}

private final class LegacyRevisionStub: MCPStub, @unchecked Sendable {
    override var watchResponse: [String: Any] { ["occasionId": 42, "products": [], "selections": []] }
}


private final class MonitorMCPStub: MCPStub, @unchecked Sendable {
    static let trace = OSAllocatedUnfairLock(initialState: [String]())

    override var watchResponse: [String: Any] {
        let changed = Self.trace.withLock { trace in
            trace.append("revision")
            return trace.filter { $0 == "revision" }.count >= 3
        }
        return ["occasionId": 42, "revision": String(repeating: changed ? "b" : "a", count: 64)]
    }

    override var extraRegistrations: [[String: Any]] {
        let changed = Self.trace.withLock { trace in
            trace.append("snapshot")
            return trace.filter { $0 == "revision" }.count >= 3
        }
        return changed ? [
            ["id": 110, "selectedProduct": false, "displayName": "Anna"],
            ["id": 111, "selectedProduct": false, "displayName": "Petr"],
        ] : []
    }
}
