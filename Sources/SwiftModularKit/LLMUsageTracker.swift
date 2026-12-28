import Foundation

/// Price of one model, in USD per million tokens — the unit every
/// provider publishes. Cached input is priced separately because most
/// providers discount it heavily; leave it `nil` to charge cached
/// tokens at the normal input rate.
public struct ModelPricing: Sendable, Equatable, Codable {
    public var inputPerMillion: Double
    public var outputPerMillion: Double
    public var cachedInputPerMillion: Double?

    public init(inputPerMillion: Double,
                outputPerMillion: Double,
                cachedInputPerMillion: Double? = nil) {
        self.inputPerMillion = max(0, inputPerMillion)
        self.outputPerMillion = max(0, outputPerMillion)
        self.cachedInputPerMillion = cachedInputPerMillion.map { max(0, $0) }
    }

    /// USD cost of one call. Cached tokens are a subset of input
    /// tokens (as providers report them), so only the uncached rest
    /// pays the full input rate.
    public func cost(for usage: TokenUsage) -> Double {
        let cachedRate = cachedInputPerMillion ?? inputPerMillion
        let uncached = usage.inputTokens - usage.cachedInputTokens
        return (Double(uncached) * inputPerMillion
            + Double(usage.cachedInputTokens) * cachedRate
            + Double(usage.outputTokens) * outputPerMillion) / 1_000_000
    }
}

/// Tokens of one LLM call, as the provider's usage object reports
/// them. Negative counts clamp to zero and cached input clamps to
/// the input total, so a malformed usage payload can never produce
/// a negative bill.
public struct TokenUsage: Sendable, Equatable, Codable {
    public let inputTokens: Int
    public let outputTokens: Int
    /// Subset of `inputTokens` served from the provider's prompt cache.
    public let cachedInputTokens: Int

    public init(inputTokens: Int, outputTokens: Int, cachedInputTokens: Int = 0) {
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cachedInputTokens = min(max(0, cachedInputTokens), self.inputTokens)
    }

    public var totalTokens: Int { inputTokens + outputTokens }

    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(inputTokens: lhs.inputTokens + rhs.inputTokens,
                   outputTokens: lhs.outputTokens + rhs.outputTokens,
                   cachedInputTokens: lhs.cachedInputTokens + rhs.cachedInputTokens)
    }
}

/// One recorded call: which model, how many tokens, what it cost.
/// `cost` is `nil` when the model had no pricing entry — the tokens
/// still count, but the tracker refuses to invent a price.
public struct UsageRecord: Sendable, Equatable, Codable {
    public let model: String
    public let usage: TokenUsage
    public let cost: Double?
    public let recordedAt: Date
}

/// What recording one call changed, so the caller can react in the
/// same breath: update a HUD, show a budget alert, or stop spending.
public struct UsageRecording: Sendable, Equatable {
    public let record: UsageRecord
    /// Budget fractions (e.g. 0.8) this call crossed for the first
    /// time. Each threshold fires once per period, never repeatedly.
    public let crossedThresholds: [Double]
    public let totalCost: Double
    public let isOverBudget: Bool
}

/// Per-model token and cost totals, most expensive first — the
/// "where did the money go" list.
public struct ModelUsageSummary: Sendable, Equatable {
    public let model: String
    public let calls: Int
    public let usage: TokenUsage
    /// Sum of priced calls only; `unpricedCalls` says how many calls
    /// had no pricing entry and are missing from this number.
    public let cost: Double
    public let unpricedCalls: Int
}

/// The pure, testable half of LLM cost accounting: feed it the usage
/// object from every response and it keeps per-model totals, a
/// running bill against an optional budget, and one-shot alerts at
/// budget fractions you choose. No networking, no persistence —
/// `records` is `Codable`, store it wherever you like.
///
/// Gateways (LiteLLM, new-api, …) do this server-side; apps that
/// call providers directly — or let users bring their own key —
/// need the same accounting on-device, before the invoice arrives.
public struct LLMUsageTracker: Sendable, Equatable, Codable {
    public var pricing: [String: ModelPricing]
    /// Spend ceiling for the period, in USD. `nil` = track only.
    public var budget: Double?
    /// Budget fractions that alert once each, e.g. `[0.5, 0.8, 1.0]`.
    public var alertThresholds: [Double]

    public private(set) var records: [UsageRecord] = []
    private var firedThresholds: Set<Double> = []

    public init(pricing: [String: ModelPricing] = [:],
                budget: Double? = nil,
                alertThresholds: [Double] = [0.5, 0.8, 1.0]) {
        self.pricing = pricing
        self.budget = budget.map { max(0, $0) }
        self.alertThresholds = alertThresholds.filter { $0 > 0 }.sorted()
    }

    // MARK: Recording

    @discardableResult
    public mutating func record(model: String,
                                usage: TokenUsage,
                                at date: Date = Date()) -> UsageRecording {
        let record = UsageRecord(model: model,
                                 usage: usage,
                                 cost: pricing[model]?.cost(for: usage),
                                 recordedAt: date)
        records.append(record)

        var crossed: [Double] = []
        if let fraction = budgetFraction {
            for threshold in alertThresholds
            where fraction >= threshold && !firedThresholds.contains(threshold) {
                firedThresholds.insert(threshold)
                crossed.append(threshold)
            }
        }
        return UsageRecording(record: record,
                              crossedThresholds: crossed,
                              totalCost: totalCost,
                              isOverBudget: isOverBudget)
    }

    /// Start a new period: records and fired alerts clear, pricing
    /// and budget stay.
    public mutating func reset() {
        records = []
        firedThresholds = []
    }

    // MARK: Totals

    /// Sum of priced calls. Unpriced calls are counted separately in
    /// `unpricedCallCount` instead of silently costing zero.
    public var totalCost: Double {
        records.compactMap(\.cost).reduce(0, +)
    }

    public var unpricedCallCount: Int {
        records.count { $0.cost == nil }
    }

    public var totalUsage: TokenUsage {
        records.reduce(TokenUsage(inputTokens: 0, outputTokens: 0)) { $0 + $1.usage }
    }

    public var summariesByModel: [ModelUsageSummary] {
        Dictionary(grouping: records, by: \.model)
            .map { model, calls in
                ModelUsageSummary(
                    model: model,
                    calls: calls.count,
                    usage: calls.reduce(TokenUsage(inputTokens: 0, outputTokens: 0)) { $0 + $1.usage },
                    cost: calls.compactMap(\.cost).reduce(0, +),
                    unpricedCalls: calls.count { $0.cost == nil }
                )
            }
            .sorted { $0.cost != $1.cost ? $0.cost > $1.cost : $0.model < $1.model }
    }

    /// Cost of calls at or after `date` — today, this session, since
    /// the last deploy.
    public func cost(since date: Date) -> Double {
        records.filter { $0.recordedAt >= date }.compactMap(\.cost).reduce(0, +)
    }

    // MARK: Budget

    /// 0…1+ of the budget spent; `nil` with no (or zero) budget.
    public var budgetFraction: Double? {
        guard let budget, budget > 0 else { return nil }
        return totalCost / budget
    }

    public var budgetRemaining: Double? {
        budget.map { $0 - totalCost }
    }

    public var isOverBudget: Bool {
        guard let budget else { return false }
        return totalCost > budget
    }

    /// What this pace costs over 30 days, from the first record to
    /// `now`. `nil` until there is at least a day of history — a
    /// projection from ten minutes of data is a scare, not a forecast.
    public func projectedMonthlyCost(now: Date = Date()) -> Double? {
        guard let first = records.map(\.recordedAt).min() else { return nil }
        let days = now.timeIntervalSince(first) / 86_400
        guard days >= 1 else { return nil }
        return totalCost / days * 30
    }
}
