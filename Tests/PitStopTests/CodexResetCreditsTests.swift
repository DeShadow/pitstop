import XCTest
@testable import PitStop

final class CodexResetCreditsTests: XCTestCase {
    func testShowsOneLinePerAvailableResetInExpiryOrder() async throws {
        let usage = try await fetchUsage(account: "saved")
        let credits = try XCTUnwrap(usage.resetCredits)
        XCTAssertEqual(credits.availableCount, 3)
        XCTAssertEqual(credits.expirations, [
            try Date.ISO8601FormatStyle().parse("2026-12-02T01:44:00Z"),
            try Date.ISO8601FormatStyle().parse("2026-12-12T01:44:00Z"),
            nil,
        ])

        let lines = Format.codexCreditLines(usage)
        XCTAssertEqual(lines.count, 4)
        XCTAssertEqual(lines[0], "3 resets")
        XCTAssertTrue(lines[1].hasPrefix("• Expires "))
        XCTAssertTrue(lines[2].hasPrefix("• Expires "))
        XCTAssertEqual(lines[3], "• No expiration")
    }

    func testDetailsFailurePreservesQuotaAndResetCount() async throws {
        let usage = try await fetchUsage(account: "throttled")
        XCTAssertEqual(usage.windows.first?.usedPercent, 25)
        XCTAssertEqual(Format.codexCreditLines(usage), [
            "2 resets", "• Expiry unavailable", "• Expiry unavailable",
        ])
    }

    func testDistinguishesZeroFromUnknownCount() async throws {
        let zero = try await fetchUsage(account: "zero")
        XCTAssertEqual(Format.codexCreditLines(zero), ["0 resets"])
        let unknown = try await fetchUsage(account: "unknown")
        XCTAssertEqual(Format.codexCreditLines(unknown), ["Reset count unavailable"])
    }

    func testBalanceSurvivesResetDetailsAndCache() async throws {
        let usage = try await fetchUsage(account: "funded")
        let cached = try JSONDecoder().decode(Codex.Usage.self, from: JSONEncoder().encode(usage))
        XCTAssertEqual(cached.creditBalance, Decimal(string: "12345.6789"))
        let amount = (Decimal(1234568) / 100).formatted()
        XCTAssertEqual(Format.codexCreditLines(cached), [
            "\(amount) credits · 1 reset", "• No expiration",
        ])
    }

    func testBalanceIsIndependentOfResetAvailability() throws {
        let zero = try Codex.parseUsage(Data(#"{"credits":{"has_credits":false,"balance":"0.00"}}"#.utf8))
        XCTAssertEqual(Format.codexCreditLines(zero), ["0 credits · Reset count unavailable"])
        let tiny = try Codex.parseUsage(Data(#"{"credits":{"balance":"0.0001"}}"#.utf8))
        let minimum = (Decimal(1) / 100).formatted()
        XCTAssertEqual(Format.codexCreditLines(tiny), ["<\(minimum) credits · Reset count unavailable"])
        let one = try Codex.parseUsage(Data(#"{"credits":{"balance":"1.00"}}"#.utf8))
        XCTAssertEqual(Format.codexCreditLines(one), ["1 credit · Reset count unavailable"])
    }

    func testUnavailableBalanceKeepsResetLinesAndOldCacheReadable() throws {
        for raw in [#"{"unlimited":true,"balance":"0"}"#, #"{"balance":null}"#,
                    #"{"balance":"1.0x"}"#, #"{"balance":"-1"}"#] {
            let data = Data(#"{"credits":\#(raw),"rate_limit_reset_credits":{"available_count":1}}"#.utf8)
            let usage = try Codex.parseUsage(data)
            XCTAssertEqual(Format.codexCreditLines(usage), ["1 reset", "• Expiry unavailable"])
        }
        let old = try JSONDecoder().decode(Codex.Usage.self, from: Data(#"{"windows":[],"fetchedAt":0}"#.utf8))
        XCTAssertNil(old.creditBalance)
    }

    private func fetchUsage(account: String) async throws -> Codex.Usage {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResetCreditsStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let creds = Codex.Creds(accessToken: "\(account)-token", refreshToken: nil,
                                accountId: account, account: .init(email: "", planLabel: ""))
        return try await Codex.fetchUsage(creds, session: session)
    }
}

private final class ResetCreditsStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let account = request.value(forHTTPHeaderField: "chatgpt-account-id")
        guard let url = request.url, let account,
              request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer \(account)-token" else {
            XCTFail("Expected a read using the requested account's credentials")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let status: Int
        let body: String
        switch (url.path, account) {
        case ("/backend-api/codex/usage", "funded"):
            status = 200
            body = """
                {"credits":{"has_credits":true,"unlimited":false,"balance":"12345.6789000000"},
                 "rate_limit_reset_credits":{"available_count":1}}
                """
        case ("/backend-api/wham/rate-limit-reset-credits", "funded"):
            status = 200
            body = #"{"available_count":1,"credits":[{"status":"available","expires_at":null}]}"#
        case ("/backend-api/codex/usage", _):
            let counts = ["saved": 3, "throttled": 2, "zero": 0]
            let summary = counts[account].map {
                #", "rate_limit_reset_credits": {"available_count": \#($0)}"#
            } ?? ""
            status = 200
            body = #"{"rate_limit": {"primary_window": {"used_percent": 25}}\#(summary)}"#
        case ("/backend-api/wham/rate-limit-reset-credits", "saved"):
            status = 200
            body = """
                {"available_count": 3, "credits": [
                    {"status": "available", "expires_at": null},
                    {"status": "available", "expires_at": "2026-12-12T01:44:00.000Z"},
                    {"status": "used", "expires_at": "2026-11-13T01:44:00Z"},
                    {"status": "available", "expires_at": "2026-12-02T01:44:00Z"}
                ]}
                """
        case ("/backend-api/wham/rate-limit-reset-credits", "throttled"):
            status = 429
            body = "{}"
        default:
            XCTFail("Unexpected request for \(account) at \(url.path)")
            status = 404
            body = "{}"
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
