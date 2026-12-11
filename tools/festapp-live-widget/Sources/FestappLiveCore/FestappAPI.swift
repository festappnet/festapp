import CryptoKit
import Foundation

public struct FestappOccasion: Decodable, Sendable, Identifiable, Hashable {
    public let id: Int64
    public let title: String
}

public enum FestappFailure: LocalizedError, Equatable, Sendable {
    case expired, permission, unavailable, invalidResponse, browser, cancelled, callbackTimeout, unregisteredClient
    case rateLimited(seconds: Int)

    public var errorDescription: String? {
        switch self {
        case .expired: "Platnost přístupu vypršela. Propojte akci znovu."
        case .permission: "Propojte na webu Festappu jednu akci a povolte její čtení."
        case .unavailable: "Festapp je momentálně nedostupný."
        case .rateLimited: "Festapp omezuje počet obnovení. Widget chvíli počká."
        case .invalidResponse: "Festapp vrátil neúplná data."
        case .browser: "Nepodařilo se otevřít připojení v prohlížeči."
        case .cancelled: "Přístup nebyl udělen."
        case .callbackTimeout: "Potvrzení z prohlížeče nedorazilo. Zkuste to znovu."
        case .unregisteredClient: "Widget zatím není aktivovaný v připojeních Festappu."
        }
    }
}

public struct WidgetAuthorization: Sendable {
    public static let issuer = URL(string: "https://mcp.vstupenky.online")!
    public static let clientID = "festapp-live-widget"
    public static let resource = issuer.appendingPathComponent("mcp")
    public static let managementURL = URL(string: "https://vstupenky.online/settings/connections")!
    public static let callbackPath = "/callback"
    static let readScopes = ["festapp:ticket-layouts:read", "festapp:people:read"]
    static let formsScope = "festapp:forms:read"
    static let productScope = "festapp:orders:read"
    static let scopes = ["openid", "offline_access"] + readScopes + [
        formsScope, productScope, "festapp:order-contacts:read", "festapp:participant-data:read",
    ]

    public let state: String
    let verifier: String

    public init() {
        state = Self.secret()
        verifier = Self.secret()
    }

    public func authorizationURL(redirect: URL) -> URL {
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        var components = URLComponents(url: Self.issuer.appendingPathComponent("auth"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            .init(name: "client_id", value: Self.clientID), .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: redirect.absoluteString), .init(name: "resource", value: Self.resource.absoluteString),
            .init(name: "scope", value: Self.scopes.joined(separator: " ")), .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
        ]
        return components.url!
    }

    public func parseCallback(target: String) -> Result<String, FestappFailure>? {
        guard target.hasPrefix(Self.callbackPath + "?"),
              let components = URLComponents(string: target), components.path == Self.callbackPath,
              let items = components.queryItems else { return nil }
        func single(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches.first?.value : nil
        }
        guard single("state") == state, single("iss") == Self.issuer.absoluteString else { return nil }
        if single("error") == "access_denied" { return .failure(.cancelled) }
        guard !items.contains(where: { $0.name == "error" }),
              let code = single("code"), !code.isEmpty, code.utf8.count <= 512,
              code.utf8.allSatisfy({ (33...126).contains($0) }) else { return .failure(.invalidResponse) }
        return .success(code)
    }

    private static func secret() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

public actor FestappAPI {
    private static let protocolVersion = "2026-07-28"
    private let http: URLSession
    private var connection: TokenResponse?
    private var expiresAt = Date.distantPast
    private var permittedOccasionID: Int64?

    public init(urlSession: URLSession? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        http = urlSession ?? URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }

    public func exchange(_ attempt: WidgetAuthorization, code: String, redirect: URL) async throws {
        try await tokens([
            "grant_type": "authorization_code", "code": code, "code_verifier": attempt.verifier,
            "redirect_uri": redirect.absoluteString,
        ])
    }

    public func restore(refreshToken: String) async throws {
        try await tokens(["grant_type": "refresh_token", "refresh_token": refreshToken])
    }

    public func refreshCredential() -> String? { connection?.refresh_token }

    public func connectedOccasion() async throws -> FestappOccasion {
        permittedOccasionID = nil
        let result: AccessProjection = try await tool("festapp_access_inspect", arguments: [:])
        guard result.occasions.count == 1, let occasion = result.occasions.first, occasion.id > 0 else {
            throw FestappFailure.permission
        }
        permittedOccasionID = occasion.id
        return occasion
    }

    public func participants(for occasionID: Int64, nameStyle: ParticipantNameStyle = .hidden) async throws -> [Participant] {
        guard permittedOccasionID == occasionID else { throw FestappFailure.permission }
        var participants: [Participant] = []
        var after: String?
        // Refresh cadence and position stay bounded for unusually large or changing rosters.
        for _ in 0..<100 {
            var arguments: [String: Any] = ["occasionId": occasionID, "limit": 100]
            if let after { arguments["after"] = after }
            let result: ParticipantProjection = try await tool("festapp_profiles_list", arguments: arguments, nameStyle: nameStyle)
            guard result.items.count <= 100 else { throw FestappFailure.invalidResponse }
            participants.append(contentsOf: result.items.map { Participant(id: $0.userId.uuidString, createdAt: "", name: $0.name) })
            if result.items.count < 100 { return participants }
            guard let next = result.items.last?.userId.uuidString.lowercased(), after.map({ next > $0 }) ?? true else {
                throw FestappFailure.invalidResponse
            }
            after = next
        }
        throw FestappFailure.invalidResponse
    }

    public func registrationForms(for occasionID: Int64) async throws -> [RegistrationForm] {
        guard permittedOccasionID == occasionID,
              connection?.scope.split(separator: " ").contains(Substring(WidgetAuthorization.formsScope)) == true else {
            throw FestappFailure.permission
        }
        var forms: [RegistrationForm] = []
        var after: Int64?
        for _ in 0..<20 {
            var arguments: [String: Any] = ["occasionId": occasionID, "limit": 50]
            if let after { arguments["after"] = after }
            let response: FormPage = try await tool("festapp_forms_list", arguments: arguments)
            let ids = response.forms.map(\.id)
            guard response.occasionId == occasionID, ids.count <= 50,
                  zip([after ?? 0] + ids, ids).allSatisfy({ $0 < $1 }),
                  response.forms.allSatisfy({ $0.capacity?.isValid != false }) else {
                throw FestappFailure.invalidResponse
            }
            forms.append(contentsOf: response.forms)
            guard let next = response.nextCursor else { return forms }
            guard next == ids.last else { throw FestappFailure.invalidResponse }
            after = next
        }
        throw FestappFailure.invalidResponse
    }

    public func registrationProducts(for occasionID: Int64) async throws -> [RegistrationProduct] {
        var products: [RegistrationProduct] = []
        var after: Int64?
        for _ in 0..<20 {
            let page = try await productPage(occasionID: occasionID, productID: nil, after: after)
            let ids = page.products.map(\.id)
            guard page.selections.isEmpty, ids.count <= 100,
                  zip([after ?? 0] + ids, ids).allSatisfy({ $0 < $1 }) else { throw FestappFailure.invalidResponse }
            products.append(contentsOf: page.products)
            guard let next = page.nextCursor else { return products }
            guard next == ids.last else { throw FestappFailure.invalidResponse }
            after = next
        }
        throw FestappFailure.invalidResponse
    }

    public func registrations(for occasionID: Int64, productID: Int64? = nil, nameStyle: ParticipantNameStyle = .hidden) async throws -> RegistrationSnapshot {
        var selections: [RegistrationSelection] = []
        var after: Int64?
        var hasTickets: Bool?
        for _ in 0..<100 {
            let page = try await productPage(occasionID: occasionID, productID: productID, after: after, registrations: true, nameStyle: nameStyle)
            let ids = page.selections.map(\.id)
            guard page.products.isEmpty, ids.count <= 100,
                  hasTickets.map({ $0 == page.hasTickets }) ?? true,
                  zip([after ?? 0] + ids, ids).allSatisfy({ $0 < $1 }) else { throw FestappFailure.invalidResponse }
            selections.append(contentsOf: page.selections)
            hasTickets = page.hasTickets
            guard let next = page.nextCursor else { return RegistrationSnapshot(hasTickets: page.hasTickets, selections: selections) }
            guard next == ids.last else { throw FestappFailure.invalidResponse }
            after = next
        }
        throw FestappFailure.invalidResponse
    }

    public func registrationRevision(for occasionID: Int64, after revision: String? = nil) async throws -> String {
        try requireProductAccess(for: occasionID)
        var watch: [String: String] = [:]
        if let revision {
            guard RegistrationRevision.isValid(revision) else { throw FestappFailure.invalidResponse }
            watch["revision"] = revision
        }
        let response: RegistrationRevision = try await tool("festapp_orders_registration_products",
                                                            arguments: ["occasionId": occasionID, "watch": watch])
        guard response.occasionId == occasionID, RegistrationRevision.isValid(response.revision) else {
            throw FestappFailure.invalidResponse
        }
        return response.revision
    }

    private func requireProductAccess(for occasionID: Int64) throws {
        guard permittedOccasionID == occasionID,
              connection?.scope.split(separator: " ").contains(Substring(WidgetAuthorization.productScope)) == true else {
            throw FestappFailure.permission
        }
    }

    private func productPage(occasionID: Int64, productID: Int64?, after: Int64?, registrations: Bool = false,
                             nameStyle: ParticipantNameStyle = .hidden) async throws -> ProductPage {
        try requireProductAccess(for: occasionID)
        var arguments: [String: Any] = ["occasionId": occasionID, "limit": 100]
        if registrations { arguments["registrations"] = true }
        if nameStyle != .hidden { arguments["nameStyle"] = nameStyle.rawValue }
        if let productID { arguments["productId"] = productID }
        if let after { arguments["after"] = after }
        let response: ProductPage = try await tool("festapp_orders_registration_products", arguments: arguments, nameStyle: nameStyle)
        guard response.occasionId == occasionID else { throw FestappFailure.invalidResponse }
        return response
    }

    public func revoke(savedRefreshToken: String? = nil) async throws {
        guard let refreshToken = connection?.refresh_token ?? savedRefreshToken else { return }
        permittedOccasionID = nil
        let request = formRequest(path: "token/revocation", values: [
            "client_id": WidgetAuthorization.clientID,
            "token": refreshToken,
            "token_type_hint": "refresh_token",
        ])
        let (_, response) = try await send(request)
        guard response.statusCode == 200 else { throw FestappFailure.unavailable }
        self.connection = nil
    }

    private func tokens(_ fields: [String: String]) async throws {
        var values = fields
        values["client_id"] = WidgetAuthorization.clientID
        values["resource"] = WidgetAuthorization.resource.absoluteString
        let (data, response) = try await send(formRequest(path: "token", values: values))
        let decoder = JSONDecoder()
        if response.statusCode != 200 {
            let failure = try? decoder.decode(TokenError.self, from: data)
            switch failure?.error {
            case "invalid_grant": throw FestappFailure.expired
            case "invalid_client": throw FestappFailure.unregisteredClient
            case "invalid_scope", "access_denied": throw FestappFailure.permission
            default: throw availabilityError(response)
            }
        }
        guard let result = try? decoder.decode(TokenResponse.self, from: data),
              result.token_type.lowercased() == "bearer", !result.access_token.isEmpty,
              !result.refresh_token.isEmpty, result.expires_in > 0 else { throw FestappFailure.invalidResponse }
        connection = result
        expiresAt = .now.addingTimeInterval(result.expires_in)
        let approved = Set(result.scope.split(separator: " ").map(String.init))
        guard WidgetAuthorization.readScopes.allSatisfy(approved.contains) else { throw FestappFailure.permission }
    }

    private func accessToken(force: Bool = false) async throws -> String {
        guard let connection else { throw FestappFailure.expired }
        if !force && expiresAt.timeIntervalSinceNow > 30 { return connection.access_token }
        // Local refresh can interrupt a watch. Finish any credential rotation before returning.
        try await Task { try await self.restore(refreshToken: connection.refresh_token) }.value
        try Task.checkCancellation()
        guard let refreshed = self.connection else { throw FestappFailure.expired }
        return refreshed.access_token
    }

    private func tool<Result: Decodable>(_ name: String, arguments: [String: Any], nameStyle: ParticipantNameStyle = .hidden) async throws -> Result {
        let id = UUID().uuidString
        let token = try await accessToken()
        var (data, response) = try await callTool(name, arguments: arguments, id: id, token: token)
        if response.statusCode == 401 {
            let updated = try await accessToken(force: true)
            (data, response) = try await callTool(name, arguments: arguments, id: id, token: updated)
        }
        switch response.statusCode {
        case 200: break
        case 401: throw FestappFailure.expired
        case 403: throw FestappFailure.permission
        default: throw availabilityError(response)
        }
        let decoder = JSONDecoder()
        decoder.userInfo[.nameStyle] = nameStyle
        let contentType = response.value(forHTTPHeaderField: "Content-Type") ?? ""
        let messages = contentType.hasPrefix("text/event-stream") ? Self.events(data) : [data]
        for message in messages {
            guard let rpc = try? decoder.decode(RPC<Result>.self, from: message), rpc.id == id else { continue }
            if let result = rpc.result?.structuredContent, result.ok, let data = result.data { return data }
            switch rpc.result?.structuredContent.error?.code {
            case "FORBIDDEN", "INSUFFICIENT_SCOPE": throw FestappFailure.permission
            case "AUTHENTICATION_REQUIRED", "MFA_REQUIRED": throw FestappFailure.expired
            default: throw FestappFailure.invalidResponse
            }
        }
        throw FestappFailure.invalidResponse
    }

    private func callTool(_ name: String, arguments: [String: Any], id: String, token: String) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: WidgetAuthorization.resource)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue("tools/call", forHTTPHeaderField: "Mcp-Method")
        request.setValue(name, forHTTPHeaderField: "Mcp-Name")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": ["name": name, "arguments": arguments, "_meta": [
                "io.modelcontextprotocol/protocolVersion": Self.protocolVersion,
                "io.modelcontextprotocol/clientCapabilities": [String: String](),
                "io.modelcontextprotocol/clientInfo": ["name": WidgetAuthorization.clientID, "version": "1.7"],
            ]],
        ])
        return try await send(request)
    }

    private func formRequest(path: String, values: [String: String]) -> URLRequest {
        var request = URLRequest(url: WidgetAuthorization.issuer.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var form = URLComponents()
        form.queryItems = values.sorted(by: { $0.key < $1.key }).map { .init(name: $0.key, value: $0.value) }
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do { (data, response) = try await http.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw FestappFailure.unavailable
        }
        guard let response = response as? HTTPURLResponse else { throw FestappFailure.invalidResponse }
        return (data, response)
    }

    private func availabilityError(_ response: HTTPURLResponse) -> FestappFailure {
        let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
        if response.statusCode == 429 || (response.statusCode == 503 && retry != nil) {
            return .rateLimited(seconds: min(300, max(15, retry ?? 60)))
        }
        return .unavailable
    }

    private static func events(_ data: Data) -> [Data] {
        String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n").compactMap { event in
                let lines = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                return lines.isEmpty ? nil : Data(lines.map { $0.dropFirst(5) }.joined(separator: "\n").utf8)
            }
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private extension CodingUserInfoKey {
    static let nameStyle = CodingUserInfoKey(rawValue: "nameStyle")!
}

private struct RPC<Payload: Decodable>: Decodable {
    struct Result: Decodable {
        struct Content: Decodable {
            struct Failure: Decodable { let code: String }
            let ok: Bool
            let data: Payload?
            let error: Failure?
        }
        let structuredContent: Content
    }
    let id: String
    let result: Result?
}

public struct RegistrationProduct: Decodable, Sendable, Identifiable, Equatable {
    public let id: Int64
    public let title: String

    public init(id: Int64, title: String) {
        self.id = id
        self.title = title
    }
}
public struct RegistrationSnapshot: Sendable {
    public let hasTickets: Bool
    public let selections: [RegistrationSelection]
    public var selectionIDs: [Int64] { selections.map(\.id) }
}

public struct RegistrationSelection: Decodable, Sendable {
    enum Field: CodingKey { case id, selectedProduct, displayName }
    public let id: Int64
    public let selectedProduct: Bool
    public let displayName: String?

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decode(Int64.self, forKey: .id)
        selectedProduct = try fields.decodeIfPresent(Bool.self, forKey: .selectedProduct) ?? false
        if let style = decoder.userInfo[.nameStyle] as? ParticipantNameStyle, style != .hidden {
            displayName = try fields.decodeIfPresent(String.self, forKey: .displayName)
        } else {
            displayName = nil
        }
    }
}
private struct RegistrationRevision: Decodable {
    let occasionId: Int64
    let revision: String

    static func isValid(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

private struct ProductPage: Decodable {
    let occasionId: Int64
    let hasTickets: Bool
    let products: [RegistrationProduct]
    let selections: [RegistrationSelection]
    let nextCursor: Int64?
}
private struct FormPage: Decodable {
    let occasionId: Int64
    let forms: [RegistrationForm]
    let nextCursor: Int64?
}
private struct AccessProjection: Decodable { let occasions: [FestappOccasion] }
private struct ParticipantProjection: Decodable {
    struct Member: Decodable {
        enum Field: CodingKey { case userId, name, surname }
        let userId: UUID
        let name: String?

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            userId = try fields.decode(UUID.self, forKey: .userId)
            if let style = decoder.userInfo[.nameStyle] as? ParticipantNameStyle, style != .hidden {
                name = try style.format(givenName: fields.decodeIfPresent(String.self, forKey: .name),
                                        surname: fields.decodeIfPresent(String.self, forKey: .surname))
            } else {
                name = nil
            }
        }
    }
    let items: [Member]
}
private struct TokenError: Decodable { let error: String }
private struct TokenResponse: Decodable {
    let access_token: String
    let refresh_token: String
    let expires_in: TimeInterval
    let token_type: String
    let scope: String
}
