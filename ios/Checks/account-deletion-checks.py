#!/usr/bin/env python3
"""Exercise the app's actual deletion transport with an offline URLProtocol fixture."""
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
source = (root / "FonadoAI/CustomerAccount.swift").read_text()
start = source.index("// Account deletion transport")
end = source.index("// End account deletion transport.", start)
transport = source[start:end]

checks = r'''
private final class DeletionFixture: URLProtocol, @unchecked Sendable {
    struct Reply {
        let status: Int
        let data: Data
        var error: URLError? = nil
    }
    struct Capture {
        let url: URL?
        let method: String?
        let authorization: String?
        let contentType: String?
        let body: Data
    }
    private static let lock = NSLock()
    private static var replies: [Reply] = []
    private static var captures: [Capture] = []
    static func reset(_ value: [Reply]) {
        lock.lock(); defer { lock.unlock() }
        replies = value; captures = []
    }
    static func captured() -> [Capture] {
        lock.lock(); defer { lock.unlock() }; return captures
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }; body.append(contentsOf: buffer.prefix(count))
            }
        }
        Self.lock.lock()
        guard !Self.replies.isEmpty else { fatalError("Unexpected extra request; live network is prohibited") }
        let reply = Self.replies.removeFirst()
        Self.captures.append(Capture(url: request.url, method: request.httpMethod,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            contentType: request.value(forHTTPHeaderField: "Content-Type"), body: body))
        Self.lock.unlock()
        if let error = reply.error { client?.urlProtocol(self, didFailWithError: error); return }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct AccountDeletionChecks {
    static func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
        guard condition() else { throw PhoneError.message("FAIL: " + label) }
        print("PASS: " + label)
    }
    static func rejected(_ operation: () async throws -> CustomerAccountDeletionReceipt) async -> Bool {
        do { _ = try await operation(); return false } catch { return true }
    }
    static func main() async throws {
        let endpoint = URL(string: "https://account-fixture.invalid/v1/account/")!
        let attempt = CustomerAccountDeletionAttempt(
            requestID: "8137545d-cea2-4bba-baf2-93634945b62f", email: "fixture@example.invalid",
            ownerID: "fixture-owner", token: String(repeating: "t", count: 43))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeletionFixture.self]
        config.urlCache = nil; config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let fields: [String: Any] = ["status": "deletion_requested", "request_id": attempt.requestID,
            "requested_at": 1_793_000_000, "complete_by": 1_795_592_000,
            "message": "Deine Löschanfrage ist eingegangen."]
        func data(_ overrides: [String: Any] = [:]) throws -> Data {
            try JSONSerialization.data(withJSONObject: fields.merging(overrides) { _, new in new })
        }
        func submit(_ value: CustomerAccountDeletionAttempt = attempt) async throws -> CustomerAccountDeletionReceipt {
            try await CustomerAccountDeletionTransport.submit(value, endpoint: endpoint, session: session)
        }
        DeletionFixture.reset([.init(status: 202, data: try data())])
        let receipt = try await submit()
        try check(receipt.status == "deletion_requested" && receipt.request_id == attempt.requestID,
                  "matching accepted receipt remains a pending deletion request")
        let sent = DeletionFixture.captured()
        try check(sent.count == 1 && sent[0].url?.absoluteString == "https://account-fixture.invalid/v1/account/deletion",
                  "POST uses the account deletion endpoint")
        try check(sent[0].method == "POST" && sent[0].authorization == "Bearer " + attempt.token
                  && sent[0].contentType == "application/json", "authenticated JSON request")
        let payload = try JSONDecoder().decode([String: String].self, from: sent[0].body)
        try check(payload == ["request_id": attempt.requestID, "confirmation": attempt.email],
                  "payload binds request ID and own email without leaking retry credentials")

        // Model a server commit whose response never reaches the client. Relaunch
        // decodes the persisted attempt, then retries its original token and ID.
        let persisted = try JSONEncoder().encode(attempt)
        DeletionFixture.reset([.init(status: 0, data: Data(), error: URLError(.networkConnectionLost)),
                               .init(status: 200, data: try data())])
        let lostReplyRejected = await rejected { try await submit() }
        try check(lostReplyRejected && DeletionFixture.captured().count == 1,
                  "lost response cannot be treated as an accepted receipt")
        let restored = try JSONDecoder().decode(CustomerAccountDeletionAttempt.self, from: persisted).validated()
        let recovered = try await submit(restored)
        let retried = DeletionFixture.captured()
        let originalBody = try JSONDecoder().decode([String: String].self, from: retried[0].body)
        let retryBody = try JSONDecoder().decode([String: String].self, from: retried[1].body)
        try check(retried.count == 2 && originalBody == retryBody && retryBody["request_id"] == attempt.requestID
                  && retried[1].authorization == retried[0].authorization && recovered.request_id == attempt.requestID,
                  "persisted retry reuses the accepted request ID and original bearer after response loss")

        let invalidReceipts: [[String: Any]] = [
            ["request_id": "a807e084-3c4c-43f4-84f3-9633445c4907"],
            ["status": "deleted"], ["status": "ok"], ["requested_at": 0], ["requested_at": -1],
            ["complete_by": 1_792_999_999], ["message": ""], ["complete_by": "tomorrow"]
        ]
        for (index, invalid) in invalidReceipts.enumerated() {
            DeletionFixture.reset([.init(status: 200, data: try data(invalid))])
            let failed = await rejected { try await submit() }
            try check(failed, "reject unsafe receipt case \(index + 1)")
        }
        for status in [400, 401, 403, 409, 429, 500, 503] {
            DeletionFixture.reset([.init(status: status, data: try data())])
            let failed = await rejected { try await submit() }
            try check(failed, "HTTP \(status) cannot become success even with a valid-looking receipt")
        }
        // A generic 401 could be the revoked bearer from an already accepted
        // request. Only an explicit negative receipt bound to this ID allows
        // the caller to discard its pending credential and ask for fresh login.
        let rejection: [String: Any] = ["error": "Bitte erneut anmelden.",
            "deletion_not_accepted": true, "request_id": attempt.requestID]
        func isDefinitivelyNotAccepted(status: Int, fields: [String: Any]) async throws -> Bool {
            DeletionFixture.reset([.init(status: status,
                data: try JSONSerialization.data(withJSONObject: fields))])
            do { _ = try await submit(); return false }
            catch CustomerAccountDeletionError.notAccepted { return true }
            catch { return false }
        }
        let provenRejected = try await isDefinitivelyNotAccepted(status: 401, fields: rejection)
        try check(provenRejected, "matching explicit 401 negative receipt permits safe reauthentication")
        let unsafeRejections: [(Int, [String: Any])] = [
            (401, ["error": "expired"]),
            (401, rejection.merging(["deletion_not_accepted": false]) { _, new in new }),
            (401, rejection.merging(["request_id": "a807e084-3c4c-43f4-84f3-9633445c4907"]) { _, new in new }),
            (401, rejection.filter { $0.key != "request_id" }),
            (401, rejection.merging(["deletion_not_accepted": "true"]) { _, new in new }),
            (200, rejection), (400, rejection), (403, rejection), (404, rejection), (500, rejection)
        ]
        for (index, item) in unsafeRejections.enumerated() {
            let definitive = try await isDefinitivelyNotAccepted(status: item.0, fields: item.1)
            try check(!definitive, "ambiguous rejection case \(index + 1) cannot discard a pending attempt")
        }
        for body in [Data("{}".utf8), Data("not-json".utf8), Data()] {
            DeletionFixture.reset([.init(status: 200, data: body)])
            let failed = await rejected { try await submit() }
            try check(failed, "missing or malformed receipt remains unconfirmed")
        }
        let invalidAttempts = [
            CustomerAccountDeletionAttempt(requestID: "not-a-uuid", email: attempt.email, ownerID: attempt.ownerID, token: attempt.token),
            CustomerAccountDeletionAttempt(requestID: attempt.requestID, email: "", ownerID: attempt.ownerID, token: attempt.token),
            CustomerAccountDeletionAttempt(requestID: attempt.requestID, email: attempt.email, ownerID: "", token: attempt.token),
            CustomerAccountDeletionAttempt(requestID: attempt.requestID, email: attempt.email, ownerID: attempt.ownerID, token: "short")
        ]
        for value in invalidAttempts {
            DeletionFixture.reset([])
            let failed = await rejected { try await submit(value) }
            try check(failed && DeletionFixture.captured().isEmpty,
                      "invalid persisted attempt is rejected before transport")
        }
        print("PASS: account deletion transport uses only in-process offline fixtures")
    }
}
'''

build = Path(os.environ.get("FONADO_CHECK_BUILD_DIR", str(root / "build/checks")))
if not build.is_absolute():
    build = root / build
build.mkdir(parents=True, exist_ok=True)
(build / "module-cache").mkdir(exist_ok=True)
fixture = build / "AccountDeletionChecks.swift"
fixture.write_text("import Foundation\n" + transport + checks)
binary = build / "AccountDeletionChecks"
subprocess.run([
    "swiftc", "-parse-as-library", "-module-cache-path", str(build / "module-cache"),
    str(root / "FonadoAI/SIPAccount.swift"), str(fixture), "-o", str(binary),
], check=True)
subprocess.run([str(binary)], check=True)
