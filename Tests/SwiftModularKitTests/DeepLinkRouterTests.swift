import XCTest
@testable import SwiftModularKit

final class DeepLinkRouterTests: XCTestCase {
    private func makeRouter() -> DeepLinkRouter {
        let router = DeepLinkRouter(
            allowedSchemes: ["https", "recipin"],
            allowedHosts: ["recipin.example.com"]
        )
        router.register("recipes/:id")
        router.register("recipes/new")
        router.register("search/*query")
        router.register("users/:userID/recipes/:id")
        return router
    }

    func testCustomSchemeHostBecomesFirstSegment() {
        let match = makeRouter().route("recipin://recipes/42")
        XCTAssertEqual(match?.pattern, "recipes/:id")
        XCTAssertEqual(match?.intParameter("id"), 42)
    }

    func testUniversalLinkMatchesSamePattern() {
        let match = makeRouter().route("https://recipin.example.com/recipes/42")
        XCTAssertEqual(match?.pattern, "recipes/:id")
        XCTAssertEqual(match?.parameter("id"), "42")
    }

    func testStaticSegmentBeatsParameterRegardlessOfOrder() {
        // "recipes/:id" was registered first; "recipes/new" must still win.
        let match = makeRouter().route("recipin://recipes/new")
        XCTAssertEqual(match?.pattern, "recipes/new")
        XCTAssertTrue(match?.parameters.isEmpty ?? false)
    }

    func testWildcardCapturesRemainingSegments() {
        let match = makeRouter().route("recipin://search/pasta/tomato/basil")
        XCTAssertEqual(match?.pattern, "search/*query")
        XCTAssertEqual(match?.parameter("query"), "pasta/tomato/basil")
    }

    func testWildcardNeedsAtLeastOneSegment() {
        XCTAssertNil(makeRouter().route("recipin://search"))
    }

    func testExtraSegmentsDoNotMatch() {
        XCTAssertNil(makeRouter().route("recipin://recipes/42/edit"))
    }

    func testMultipleParametersCaptureIndependently() {
        let match = makeRouter().route("recipin://users/7/recipes/42")
        XCTAssertEqual(match?.parameter("userID"), "7")
        XCTAssertEqual(match?.intParameter("id"), 42)
    }

    func testDisallowedSchemeNeverRoutes() {
        XCTAssertNil(makeRouter().route("evil://recipes/42"))
        XCTAssertNil(makeRouter().route("http://recipin.example.com/recipes/42"))
    }

    func testDisallowedHostNeverRoutes() {
        XCTAssertNil(makeRouter().route("https://phishing.example.com/recipes/42"))
    }

    func testSchemeAndHostAreCaseInsensitivePathIsNot() {
        XCTAssertNotNil(makeRouter().route("HTTPS://RECIPIN.EXAMPLE.COM/recipes/42"))
        XCTAssertNil(makeRouter().route("https://recipin.example.com/Recipes/42"))
    }

    func testPercentEncodedSegmentDecodesWithoutSplitting() {
        let router = DeepLinkRouter()
        router.register("tags/:name")
        let match = router.route("app://tags/swift%20ui%2Fkit")
        XCTAssertEqual(match?.parameter("name"), "swift ui/kit")
    }

    func testQueryItemsFirstValueWinsAndTypedAccessors() {
        let match = makeRouter().route(
            "recipin://recipes/42?source=push&source=evil&preview=true"
        )
        XCTAssertEqual(match?.query("source"), "push")
        XCTAssertEqual(match?.boolQuery("preview"), true)
        XCTAssertNil(match?.boolQuery("source"))
    }

    func testNonNumericParameterFailsIntParsingNotRouting() {
        let match = makeRouter().route("recipin://recipes/abc")
        XCTAssertEqual(match?.parameter("id"), "abc")
        XCTAssertNil(match?.intParameter("id"))
    }

    func testInvalidPatternsAreRejected() {
        let router = DeepLinkRouter()
        XCTAssertFalse(router.register(""))
        XCTAssertFalse(router.register("recipes/:"))
        XCTAssertFalse(router.register("*/edit"))
        XCTAssertFalse(router.register("users/:id/recipes/:id"))
        XCTAssertTrue(router.patterns.isEmpty)
    }

    func testDuplicateRegistrationIsNoOpAndUnregisterWorks() {
        let router = DeepLinkRouter()
        XCTAssertTrue(router.register("recipes/:id"))
        XCTAssertTrue(router.register("recipes/:id"))
        XCTAssertEqual(router.patterns, ["recipes/:id"])
        XCTAssertTrue(router.canHandle(URL(string: "app://recipes/1")!))
        router.unregister("recipes/:id")
        XCTAssertFalse(router.canHandle(URL(string: "app://recipes/1")!))
    }

    func testTrailingSlashAndFragmentAreIgnored() {
        let match = makeRouter().route("recipin://recipes/42/#ingredients")
        XCTAssertEqual(match?.intParameter("id"), 42)
    }

    func testBuildingURLRoundTripsThroughRouter() {
        let router = makeRouter()
        let url = router.url(
            for: "recipes/:id",
            parameters: ["id": "42"],
            query: ["source": "share"],
            scheme: "https",
            host: "recipin.example.com"
        )
        XCTAssertEqual(url?.absoluteString, "https://recipin.example.com/recipes/42?source=share")
        XCTAssertEqual(url.flatMap(router.route)?.intParameter("id"), 42)
    }

    func testBuildingURLEncodesStructuralCharactersInValues() {
        let router = makeRouter()
        let url = router.url(
            for: "search/*query",
            parameters: ["query": "a/b"],
            scheme: "recipin"
        )
        // Wildcard values keep their slashes by design; a plain
        // parameter must not.
        XCTAssertEqual(url?.absoluteString, "recipin://search/a/b")
        XCTAssertEqual(url.flatMap(router.route)?.parameter("query"), "a/b")

        let single = router.url(
            for: "recipes/:id",
            parameters: ["id": "42/evil?x=1"],
            scheme: "https",
            host: "recipin.example.com"
        )
        XCTAssertEqual(
            single?.absoluteString,
            "https://recipin.example.com/recipes/42%2Fevil%3Fx=1"
        )
        XCTAssertEqual(single.flatMap(router.route)?.parameter("id"), "42/evil?x=1")
    }

    func testBuildingURLFailsOnMissingParameter() {
        let router = makeRouter()
        XCTAssertNil(router.url(for: "recipes/:id", scheme: "https", host: "recipin.example.com"))
        XCTAssertNil(router.url(for: "recipes/:id", parameters: ["id": ""], scheme: "https"))
    }

    func testRelativeStringDoesNotRoute() {
        XCTAssertNil(makeRouter().route("recipes/42"))
        XCTAssertNil(makeRouter().route("not a url"))
    }
}
