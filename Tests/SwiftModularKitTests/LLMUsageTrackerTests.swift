import XCTest
@testable import SwiftModularKit

final class LLMUsageTrackerTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // $3 / $15 per million in/out, cached input $0.30.
    private let pricing = ModelPricing(inputPerMillion: 3,
                                       outputPerMillion: 15,
                                       cachedInputPerMillion: 0.3)

    func testCostMathWithCachedInput() {
        // 800k uncached + 200k cached + 100k output
        // = 2.40 + 0.06 + 1.50 = 3.96
        let usage = TokenUsage(inputTokens: 1_000_000,
                               outputTokens: 100_000,
                               cachedInputTokens: 200_000)
        XCTAssertEqual(pricing.cost(for: usage), 3.96, accuracy: 0.0001)
    }

    func testCachedDefaultsToInputRate() {
        let flat = ModelPricing(inputPerMillion: 2, outputPerMillion: 8)
        let usage = TokenUsage(inputTokens: 500_000, outputTokens: 0,
                               cachedInputTokens: 500_000)
        XCTAssertEqual(flat.cost(for: usage), 1.0, accuracy: 0.0001)
    }

    func testMalformedUsageClampsInsteadOfGoingNegative() {
        let usage = TokenUsage(inputTokens: 100, outputTokens: -5,
                               cachedInputTokens: 999)
        XCTAssertEqual(usage.outputTokens, 0)
        XCTAssertEqual(usage.cachedInputTokens, 100)
        XCTAssertGreaterThanOrEqual(pricing.cost(for: usage), 0)
    }

    func testRecordAccumulatesTotalsAndSummaries() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing,
                                                 "small": ModelPricing(inputPerMillion: 0.5,
                                                                       outputPerMillion: 1.5)])
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(0))
        tracker.record(model: "small",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(60))
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 0, outputTokens: 100_000),
                       at: at(120))

        XCTAssertEqual(tracker.totalCost, 4.5 + 0.65 + 1.5, accuracy: 0.0001)
        XCTAssertEqual(tracker.totalUsage.totalTokens, 2_300_000)
        XCTAssertEqual(tracker.summariesByModel.map(\.model), ["big", "small"])
        XCTAssertEqual(tracker.summariesByModel[0].calls, 2)
        XCTAssertEqual(tracker.cost(since: at(60)), 0.65 + 1.5, accuracy: 0.0001)
    }

    func testUnknownModelCountsTokensButNotInventedCost() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing])
        let result = tracker.record(model: "mystery",
                                    usage: TokenUsage(inputTokens: 10_000, outputTokens: 1_000),
                                    at: at(0))
        XCTAssertNil(result.record.cost)
        XCTAssertEqual(tracker.totalCost, 0)
        XCTAssertEqual(tracker.unpricedCallCount, 1)
        XCTAssertEqual(tracker.totalUsage.totalTokens, 11_000)
        XCTAssertEqual(tracker.summariesByModel[0].unpricedCalls, 1)
    }

    func testBudgetThresholdsFireOnceEach() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing], budget: 10)
        // $4.50 → 45%: nothing yet.
        var result = tracker.record(model: "big",
                                    usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                                    at: at(0))
        XCTAssertEqual(result.crossedThresholds, [])
        XCTAssertFalse(result.isOverBudget)
        // +$4.50 → 90%: crosses 0.5 and 0.8 together.
        result = tracker.record(model: "big",
                                usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                                at: at(60))
        XCTAssertEqual(result.crossedThresholds, [0.5, 0.8])
        // +$1.50 → $10.50: crosses 1.0, over budget, old ones stay quiet.
        result = tracker.record(model: "big",
                                usage: TokenUsage(inputTokens: 0, outputTokens: 100_000),
                                at: at(120))
        XCTAssertEqual(result.crossedThresholds, [1.0])
        XCTAssertTrue(result.isOverBudget)
        XCTAssertEqual(tracker.budgetRemaining ?? 0, -0.5, accuracy: 0.0001)
        // More spend: no threshold repeats.
        result = tracker.record(model: "big",
                                usage: TokenUsage(inputTokens: 0, outputTokens: 100_000),
                                at: at(180))
        XCTAssertEqual(result.crossedThresholds, [])
    }

    func testNoBudgetMeansNoAlertsAndNoFraction() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing])
        let result = tracker.record(model: "big",
                                    usage: TokenUsage(inputTokens: 10_000_000, outputTokens: 0),
                                    at: at(0))
        XCTAssertEqual(result.crossedThresholds, [])
        XCTAssertNil(tracker.budgetFraction)
        XCTAssertNil(tracker.budgetRemaining)
        XCTAssertFalse(tracker.isOverBudget)
    }

    func testResetClearsPeriodButKeepsConfig() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing], budget: 5)
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(0))
        tracker.reset()
        XCTAssertEqual(tracker.totalCost, 0)
        XCTAssertTrue(tracker.records.isEmpty)
        // Thresholds can fire again in the new period.
        let result = tracker.record(model: "big",
                                    usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                                    at: at(60))
        XCTAssertEqual(result.crossedThresholds, [0.5, 0.8])
    }

    func testProjectedMonthlyCostNeedsADayOfHistory() {
        var tracker = LLMUsageTracker(pricing: ["big": pricing])
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(0))
        XCTAssertNil(tracker.projectedMonthlyCost(now: at(3600)))
        // $4.50 over 3 days → $45 over 30.
        XCTAssertEqual(tracker.projectedMonthlyCost(now: at(3 * 86_400)) ?? 0,
                       45, accuracy: 0.0001)
    }

    func testCodableRoundTripPreservesTotalsAndFiredAlerts() throws {
        var tracker = LLMUsageTracker(pricing: ["big": pricing], budget: 10)
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(0))
        tracker.record(model: "big",
                       usage: TokenUsage(inputTokens: 1_000_000, outputTokens: 100_000),
                       at: at(60))

        let restored = try JSONDecoder().decode(
            LLMUsageTracker.self,
            from: JSONEncoder().encode(tracker))
        XCTAssertEqual(restored, tracker)
        XCTAssertEqual(restored.totalCost, 9, accuracy: 0.0001)

        // Fired thresholds survive the round trip: 0.5/0.8 stay quiet.
        var mutable = restored
        let result = mutable.record(model: "big",
                                    usage: TokenUsage(inputTokens: 0, outputTokens: 10_000),
                                    at: at(120))
        XCTAssertEqual(result.crossedThresholds, [])
    }
}
