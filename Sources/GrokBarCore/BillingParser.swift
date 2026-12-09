import Foundation

public struct RPCError: Decodable, Error, Sendable, Equatable {
    public let code: Int
    public let message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }
}

public enum BillingProtocolError: Error, LocalizedError, Equatable {
    case malformedResponse
    case missingBilling
    case requestFailed(RPCError)

    public var errorDescription: String? {
        switch self {
        case .malformedResponse:
            return "Grok returned a malformed response"
        case .missingBilling:
            return "Grok didn't return billing information"
        case let .requestFailed(error):
            if error.message.localizedCaseInsensitiveContains("grok login")
                || error.message.localizedCaseInsensitiveContains("authentication required") {
                return "Sign in with grok login"
            }
            return error.message
        }
    }
}

public struct BillingProbe: Sendable, Equatable {
    public let billing: BillingConfigResponse?
    public let error: RPCError?

    public init(billing: BillingConfigResponse?, error: RPCError?) {
        self.billing = billing
        self.error = error
    }
}

public enum BillingResponseParser {
    /// Reads newline-delimited JSON-RPC. The billing result is the message whose id is 1.
    public static func parse(_ data: Data) throws -> BillingProbe {
        let decoder = JSONDecoder()
        var sawJSON = false
        var billing: BillingConfigResponse?
        var error: RPCError?

        for line in data.split(separator: 0x0A) where !line.isEmpty {
            guard let header = try? decoder.decode(ResponseHeader.self, from: Data(line)) else { continue }
            sawJSON = true
            guard header.id == 1 else { continue }
            if let headerError = header.error {
                error = headerError
            } else if let usage = try? decoder.decode(AccountUsageResponse.self, from: Data(line)),
                      usage.result.kind == AccountUsage.planUsageKind {
                billing = usage.result.billingResponse
            } else if let response = try? decoder.decode(BillingResponse.self, from: Data(line)) {
                billing = response.result
            } else {
                throw BillingProtocolError.malformedResponse
            }
        }

        guard sawJSON else { throw BillingProtocolError.malformedResponse }
        if let error { throw BillingProtocolError.requestFailed(error) }
        guard billing != nil else { throw BillingProtocolError.missingBilling }
        return BillingProbe(billing: billing, error: nil)
    }

    private struct ResponseHeader: Decodable {
        let id: Int?
        let error: RPCError?
    }

    private struct BillingResponse: Decodable {
        let result: BillingConfigResponse
    }

    private struct AccountUsageResponse: Decodable {
        let result: AccountUsage
    }
}

/// The result of `_x.ai/account/usage`, which replaced `_x.ai/billing` in Grok CLI 2.0
/// ("Grok Build"). For example:
/// `{"kind":"planUsage","plan":"Premium","period":"weekly","usedPercent":71.09,"resetsAtMs":1796866885564,
///   "onDemand":{"mode":"unlimited","usedCents":0}}`
public struct AccountUsage: Decodable, Sendable, Equatable {
    public static let planUsageKind = "planUsage"

    public var kind: String?
    public var plan: String?
    public var period: String?
    public var usedPercent: Double?
    public var resetsAtMs: Double?

    public init(kind: String? = planUsageKind, plan: String? = nil, period: String? = nil, usedPercent: Double? = nil, resetsAtMs: Double? = nil) {
        self.kind = kind
        self.plan = plan
        self.period = period
        self.usedPercent = usedPercent
        self.resetsAtMs = resetsAtMs
    }

    /// The same limit in the billing shape, so `UsageLimitMapper` gives it the `limit.id` the
    /// billing call gave it (`credits:10080` for a weekly plan) and its history continues.
    /// The period type carries the window length, because this result has no period start.
    public var billingResponse: BillingConfigResponse {
        let end = resetsAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let type = period.map { "BILLING_PERIOD_TYPE_\($0.uppercased())" }
        return BillingConfigResponse(
            config: BillingConfig(
                creditUsagePercent: usedPercent,
                currentPeriod: BillingPeriod(type: type, start: nil, end: end.map { formatter.string(from: $0) })
            ),
            subscriptionTier: plan
        )
    }
}
