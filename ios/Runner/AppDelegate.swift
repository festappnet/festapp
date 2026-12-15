import AuthenticationServices
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var passkeyController: ASAuthorizationController?
  private var passkeyResult: FlutterResult?
  private var passkeyAnchor: ASPresentationAnchor?
  private var passkeyTimeout: Task<Void, Never>?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let passkeys = FlutterMethodChannel(
      name: "festapp/passkey", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    let webmailNotifications = FlutterMethodChannel(
      name: "festapp/webmail-notifications", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    webmailNotifications.setMethodCallHandler { call, result in
      Self.handleWebmailNotificationCall(call, result: result)
    }
    passkeys.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "passkey_operation_unavailable", message: nil, details: nil))
        return
      }
      switch call.method {
      case "isAvailable":
        if #available(iOS 16.0, *) {
          result(true)
        } else {
          result(false)
        }
      case "getCredential":
        guard #available(iOS 16.0, *) else {
          result(FlutterError(code: "passkey_operation_unavailable", message: nil, details: nil))
          return
        }
        self.getPasskey(options: call.arguments as? String, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func webmailPayload(_ request: UNNotificationRequest) -> [String: AnyHashable]? {
    let raw = request.content.userInfo["custom"]
    var custom = raw as? [String: Any]
    if custom == nil, let encoded = raw as? String, let data = encoded.data(using: .utf8) {
      custom = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    guard let payload = custom?["a"] as? [String: Any],
      payload["kind"] as? String == "webmail_incoming",
      let organization = payload["organization"] as? Int, organization > 0,
      let recipient = payload["recipient"] as? String,
      let mailbox = payload["mailbox"] as? String,
      let message = payload["message"] as? String
    else { return nil }
    return ["identifier": request.identifier, "kind": "webmail_incoming",
            "organization": organization, "recipient": recipient, "mailbox": mailbox, "message": message]
  }

  private static func handleWebmailNotificationCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    switch call.method {
    case "delivered":
      center.getDeliveredNotifications { notifications in
        let payloads = notifications.compactMap { webmailPayload($0.request) }
        DispatchQueue.main.async { result(payloads) }
      }
    case "dismiss":
      let requested = call.arguments as? [[String: AnyHashable]] ?? []
      center.getDeliveredNotifications { notifications in
        let identifiers = notifications.compactMap { notification -> String? in
          guard let payload = webmailPayload(notification.request), requested.contains(payload)
          else { return nil }
          return notification.request.identifier
        }
        if !identifiers.isEmpty { center.removeDeliveredNotifications(withIdentifiers: identifiers) }
        DispatchQueue.main.async { result(nil) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(iOS 16.0, *)
  private func getPasskey(options: String?, result: @escaping FlutterResult) {
    guard passkeyController == nil,
      let anchor = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.activationState == .foregroundActive })?.keyWindow
    else {
      result(FlutterError(code: "passkey_provider_unavailable", message: nil, details: nil))
      return
    }
    guard let data = options?.data(using: .utf8),
      let requestOptions = try? JSONDecoder().decode(PasskeyRequestOptions.self, from: data),
      !requestOptions.rpId.isEmpty,
      let challenge = decodeBase64URL(requestOptions.challenge), !challenge.isEmpty
    else {
      result(FlutterError(code: "passkey_response_invalid", message: nil, details: nil))
      return
    }

    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
      relyingPartyIdentifier: requestOptions.rpId)
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    for credential in requestOptions.allowCredentials ?? [] {
      guard credential.type == "public-key", let id = decodeBase64URL(credential.id), !id.isEmpty else {
        result(FlutterError(code: "passkey_response_invalid", message: nil, details: nil))
        return
      }
      request.allowedCredentials.append(ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: id))
    }
    let controller = ASAuthorizationController(authorizationRequests: [request])
    passkeyResult = result
    passkeyAnchor = anchor
    passkeyController = controller
    controller.delegate = self
    controller.presentationContextProvider = self
    // The broker expires challenges after two minutes. Reserve time to submit the assertion.
    passkeyTimeout = Task { @MainActor [weak self, weak controller] in
      try? await Task.sleep(nanoseconds: 100_000_000_000)
      guard !Task.isCancelled, let self, let controller,
        self.passkeyController === controller
      else { return }
      self.failPasskey(controller, code: "passkey_timed_out")
      controller.cancel()
    }
    controller.performRequests()
  }

  private func finishPasskey(_ controller: ASAuthorizationController, _ response: Any) {
    guard passkeyController === controller else { return }
    let result = passkeyResult
    passkeyTimeout?.cancel()
    passkeyTimeout = nil
    passkeyController = nil
    passkeyAnchor = nil
    passkeyResult = nil
    result?(response)
  }

  private func failPasskey(_ controller: ASAuthorizationController, code: String) {
    finishPasskey(controller, FlutterError(code: code, message: nil, details: nil))
  }
}

extension AppDelegate: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
  func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
    passkeyAnchor ?? ASPresentationAnchor()
  }

  func authorizationController(
    controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization
  ) {
    guard #available(iOS 16.0, *),
      let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion
    else {
      failPasskey(controller, code: "passkey_response_invalid")
      return
    }
    let id = encodeBase64URL(assertion.credentialID)
    let payload: [String: Any] = [
      "id": id, "rawId": id, "type": "public-key", "authenticatorAttachment": "platform",
      "clientExtensionResults": [String: String](),
      "response": [
        "clientDataJSON": encodeBase64URL(assertion.rawClientDataJSON),
        "authenticatorData": encodeBase64URL(assertion.rawAuthenticatorData),
        "signature": encodeBase64URL(assertion.signature),
        "userHandle": encodeBase64URL(assertion.userID),
      ],
    ]
    guard let json = try? JSONSerialization.data(withJSONObject: payload),
      let response = String(data: json, encoding: .utf8)
    else {
      failPasskey(controller, code: "passkey_response_invalid")
      return
    }
    finishPasskey(controller, response)
  }

  func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
    let code: String
    switch (error as? ASAuthorizationError)?.code {
    case .canceled: code = "passkey_cancelled"
    case .notInteractive: code = "passkey_interrupted"
    case .invalidResponse: code = "passkey_response_invalid"
    default: code = "passkey_provider_failed"
    }
    failPasskey(controller, code: code)
  }
}

private struct PasskeyRequestOptions: Decodable {
  struct Credential: Decodable {
    let id: String
    let type: String
  }

  let rpId: String
  let challenge: String
  let allowCredentials: [Credential]?
}

private func decodeBase64URL(_ value: String) -> Data? {
  let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
  return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4))
}

private func encodeBase64URL(_ value: Data) -> String {
  value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
