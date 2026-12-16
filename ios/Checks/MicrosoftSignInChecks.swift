import CryptoKit
import Foundation

private final class Fixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        precondition(request.url?.absoluteString == "https://api.fonado.ai/v1/account/entra/exchange")
        precondition(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "Authorization") == nil)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"token":"test-only"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main
struct MicrosoftSignInChecks {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let required = Data(#"{"code":"entra_required"}"#.utf8)
        let suspended = Data(#"{"code":"entra_suspended"}"#.utf8)
        precondition(MicrosoftAccess.rejection(status: 403, data: required) == .required)
        for status in [200, 400, 401, 429, 500] {
            precondition(MicrosoftAccess.rejection(status: status, data: required) == nil)
        }
        for status in [401, 403] {
            precondition(MicrosoftAccess.rejection(status: status, data: suspended) == .suspended)
        }
        for body in [#"{"error":"entra_required"}"#, #"{"code":"other"}"#, "{}", "bad"] {
            precondition(MicrosoftAccess.rejection(status: 403, data: Data(body.utf8)) == nil)
        }
        print("PASS: Microsoft policy requires a matching HTTP status and an explicit machine-readable code")
        for platform in [MicrosoftSignIn.Platform.ios, .macos] {
            let flow = MicrosoftSignIn(platform: platform)
            let start = URLComponents(url: flow.startURL, resolvingAgainstBaseURL: false)!
            precondition(start.scheme == "https" && start.host == "konto.fonado.ai" && start.path == "/v1/cloud/entra/native")
            let query = Dictionary(uniqueKeysWithValues: start.queryItems!.map { ($0.name, $0.value!) })
            let state = query["state"]!, challenge = query["challenge"]!
            precondition(query.count == 3 && query["platform"] == platform.rawValue && state.count == 43 && challenge.count == 43)
            let prefix = "ai.fonado.\(platform.rawValue)://entra/callback"
            let code = String(repeating: "Ab0-_", count: 8) + "xyz"
            let valid = "\(prefix)?state=\(state)&code=\(code)"
            let callback = URL(string: valid)!
            let device = platform == .macos ? UUID().uuidString.lowercased() : nil
            let request = try flow.exchangeRequest(for: callback, deviceID: device)
            let body = try JSONDecoder().decode([String:String].self, from: request.httpBody!)
            let verifier = body["verifier"]!
            precondition(verifier.count == 43 && verifier != state && !flow.startURL.absoluteString.contains(verifier))
            let digest = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            precondition(challenge == digest.dropLast().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"))
            precondition(body["code"] == code && body["device_id"] == device)
            precondition(body.count == (device == nil ? 2 : 4) && (body["device_name"] != nil) == (device != nil))
            let reply: [String:String] = try await flow.exchange(callback, using: session, deviceID: device)
            precondition(reply["token"] == "test-only")
            print("PASS: \(platform) in-memory PKCE, callback and offline exchange with expected device binding")

            let other = MicrosoftSignIn(platform: platform)
            precondition((try? other.exchangeRequest(for: callback)) == nil)
            for unsafe in [
                valid.replacingOccurrences(of: "ai.fonado.", with: "evil."),
                valid.replacingOccurrences(of: "://entra", with: "://entra.invalid"),
                valid.replacingOccurrences(of: "://entra", with: "://user@entra:443"),
                valid.replacingOccurrences(of: "/callback", with: "/callback/other"),
                valid + "#other", valid + "&state=\(state)", valid + "&code=\(code)", valid + "&error=failed",
                "\(prefix)?code=\(code)", "\(prefix)?state=\(state)&code=short",
                "\(prefix)?state=\(state)&code=\(code.dropLast())!", "\(prefix)?state=\(state)&token=\(code)"
            ] {
                precondition((try? flow.exchangeRequest(for: URL(string: unsafe)!)) == nil)
            }
            do {
                _ = try flow.exchangeRequest(for: URL(string: "\(prefix)?state=\(state)&error=cancelled")!)
                preconditionFailure("Cancellation treated as login")
            } catch is CancellationError {}
            do {
                _ = try flow.exchangeRequest(for: URL(string: "\(prefix)?state=\(state)&error=unlinked")!)
                preconditionFailure("Unlinked account accepted")
            } catch { precondition(error.localizedDescription.contains("Microsoft 365")) }
            print("PASS: \(platform) wrong state, malformed redirects, duplicate parameters, cancellation and unlinked account")
        }
    }
}
