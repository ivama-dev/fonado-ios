import AuthenticationServices
import CryptoKit
import Foundation

/// Only machine-readable responses from the account service determine sign-in policy.
enum MicrosoftAccess: String, LocalizedError {
    case required = "entra_required"
    case suspended = "entra_suspended"

    var errorDescription: String? {
        switch self {
        case .required: return "Deine Firma verlangt die Anmeldung mit Microsoft. Bitte wähle „Mit Microsoft anmelden“."
        case .suspended: return "Dein Zugang zu dieser Firma ist gesperrt. Bitte wende dich an deine Administration."
        }
    }

    static func rejection(status: Int, data: Data) -> Self? {
        struct Response: Decodable { let code: String }
        guard status == 403 || status == 401,
              let reply = try? JSONDecoder().decode(Response.self, from: data),
              let reason = Self(rawValue: reply.code),
              reason == .suspended || status == 403 else { return nil }
        return reason
    }
}

/// A single, in-memory Fonado login. Only the PKCE challenge goes to the browser.
/// AuthenticationServices owns the callback for the duration of this attempt.
struct MicrosoftSignIn {
    enum Platform: String { case ios, macos }
    let platform: Platform
    private let verifier = randomSecret()
    private let state = randomSecret()
    private let deadline = ContinuousClock.now.advanced(by: .seconds(600))
    private var scheme: String { "ai.fonado." + platform.rawValue }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func randomSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { base64URL(Data($0)) }
    }

    var startURL: URL {
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        return URL(string: "https://konto.fonado.ai/v1/cloud/entra/native?platform=\(platform.rawValue)&challenge=\(challenge)&state=\(state)")!
    }

    @MainActor
    func authorize() async throws -> URL {
        #if os(macOS)
        let anchor = NSApp.keyWindow ?? NSApp.mainWindow
        #else
        let anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication }?.keyWindow
        #endif
        guard let anchor else { throw PhoneError.message("Öffne Fonado und versuche die Anmeldung erneut.") }
        return try await MicrosoftSignInBrowser(anchor: anchor).open(startURL, scheme: scheme, deadline: deadline)
    }

    func exchangeRequest(for callback: URL, deviceID: String? = nil) throws -> URLRequest {
        let invalid = PhoneError.message("Die Microsoft-Anmeldung ist ungültig oder abgelaufen. Bitte erneut anmelden.")
        guard ContinuousClock.now < deadline, callback.absoluteString.hasPrefix(scheme + "://entra/callback?"),
              let url = URLComponents(url: callback, resolvingAgainstBaseURL: false), url.fragment == nil,
              let items = url.percentEncodedQueryItems, items.count == 2,
              items.contains(URLQueryItem(name: "state", value: state)),
              let field = items.first(where: { $0.name != "state" }), let value = field.value else {
            throw invalid
        }
        if field.name == "error" {
            switch value {
            case "cancelled": throw CancellationError()
            case "entra_suspended": throw MicrosoftAccess.suspended
            case "unlinked": throw PhoneError.message("Verknüpfe dein Microsoft-Firmenkonto zuerst im Fonado-Kundenportal unter „Microsoft 365“.")
            case "failed": throw PhoneError.message("Die Microsoft-Anmeldung ist fehlgeschlagen. Bitte versuche es erneut.")
            default: throw invalid
            }
        }
        guard field.name == "code", value.range(of: #"^[A-Za-z0-9_-]{43}\z"#, options: .regularExpression) != nil else {
            throw invalid
        }
        var body = ["code": value, "verifier": verifier]
        if let deviceID {
            body["device_id"] = deviceID
            body["device_name"] = String(ProcessInfo.processInfo.hostName.prefix(80))
        }
        var request = URLRequest(url: URL(string: "https://api.fonado.ai/v1/account/entra/exchange")!)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private struct Failure: Decodable { let error: String }

    func exchange<T: Decodable>(_ callback: URL, using session: URLSession, deviceID: String? = nil) async throws -> T {
        try Task.checkCancellation()
        let request = try exchangeRequest(for: callback, deviceID: deviceID)
        let (data, response) = try await session.data(for: request, delegate: NoSignInRedirects())
        try Task.checkCancellation()
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let result = try? JSONDecoder().decode(T.self, from: data) else {
            if let http = response as? HTTPURLResponse,
               let reason = MicrosoftAccess.rejection(status: http.statusCode, data: data) {
                throw reason
            }
            throw PhoneError.message((try? JSONDecoder().decode(Failure.self, from: data).error)
                                     ?? "Die Microsoft-Anmeldung konnte nicht abgeschlossen werden.")
        }
        return result
    }
}

// Never forward a one-time code and its verifier to a redirect target.
final class NoSignInRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
private final class MicrosoftSignInBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor
    private var browser: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?

    init(anchor: ASPresentationAnchor) { self.anchor = anchor }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }

    func open(_ url: URL, scheme: String, deadline: ContinuousClock.Instant) async throws -> URL {
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            finish(.failure(PhoneError.message("Die Microsoft-Anmeldung ist abgelaufen. Bitte erneut anmelden.")))
        }
        defer { timeout.cancel(); browser?.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, error in
                    Task { @MainActor in
                        if let callback, error == nil {
                            self?.finish(.success(callback))
                        } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                            self?.finish(.failure(CancellationError()))
                        } else {
                            self?.finish(.failure(PhoneError.message("Die Microsoft-Anmeldung konnte nicht abgeschlossen werden.")))
                        }
                    }
                }
                browser = session
                session.presentationContextProvider = self
                if !session.start() {
                    finish(.failure(PhoneError.message("Der Browser konnte nicht geöffnet werden.")))
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        guard let continuation = pending else { return }
        pending = nil
        continuation.resume(with: result)
    }
}
