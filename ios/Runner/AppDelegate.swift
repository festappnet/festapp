import AuthenticationServices
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var passkeyController: ASAuthorizationController?
  private var passkeyResult: FlutterResult?
  private var passkeyAnchor: ASPresentationAnchor?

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

  @available(iOS 16.0, *)
  private func getPasskey(options: String?, result: @escaping FlutterResult) {
    guard passkeyController == nil,
      let data = options?.data(using: .utf8),
      let requestOptions = try? JSONDecoder().decode(PasskeyRequestOptions.self, from: data),
      let challenge = decodeBase64URL(requestOptions.challenge), !challenge.isEmpty,
      let anchor = UIApplication.shared.connectedScenes
        .compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.activationState == .foregroundActive })?.keyWindow
    else {
      result(FlutterError(code: "passkey_operation_unavailable", message: nil, details: nil))
      return
    }

    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
      relyingPartyIdentifier: requestOptions.rpId)
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    for credential in requestOptions.allowCredentials ?? [] {
      guard credential.type == "public-key", let id = decodeBase64URL(credential.id) else {
        result(FlutterError(code: "passkey_operation_unavailable", message: nil, details: nil))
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
    controller.performRequests()
  }

  private func finishPasskey(_ controller: ASAuthorizationController, _ response: Any?) {
    guard passkeyController === controller else { return }
    let result = passkeyResult
    passkeyController = nil
    passkeyAnchor = nil
    passkeyResult = nil
    result?(response ?? FlutterError(code: "passkey_operation_unavailable", message: nil, details: nil))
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
      finishPasskey(controller, nil)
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
    let json = try? JSONSerialization.data(withJSONObject: payload)
    finishPasskey(controller, json.flatMap { String(data: $0, encoding: .utf8) })
  }

  func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
    finishPasskey(controller, nil)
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
