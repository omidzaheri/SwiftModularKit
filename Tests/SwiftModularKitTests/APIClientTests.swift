import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftModularKit

private struct User: Decodable, Sendable, Equatable {
    let id: Int
    let name: String
}

private struct CreateUser: Encodable, Sendable {
    let name: String
}

/// Records every request and replays queued responses in order; the
/// last response repeats if the client asks again.
private actor StubTransport: APITransport {
    enum Outcome: Sendable {
        case respond(statusCode: Int, body: String)
        case fail(String)
    }

    private var outcomes: [Outcome]
    private(set) var requests: [URLRequest] = []

    init(_ outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let outcome = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        switch outcome {
        case .respond(let statusCode, let body):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(body.utf8), response)
        case .fail(let message):
            throw APIError.transport(message)
        }
    }
}

final class APIClientTests: XCTestCase {
    private func makeClient(
        transport: StubTransport,
        tokenProvider: @escaping @Sendable () async -> String? = { nil }
    ) -> APIClient {
        APIClient(
            baseURL: URL(string: "https://api.example.com/v1")!,
            transport: transport,
            retryPolicy: RetryPolicy(
                maxAttempts: 3,
                initialDelay: .milliseconds(1),
                maxDelay: .milliseconds(5),
                jitter: 0
            ),
            defaultHeaders: ["X-App-Version": "1.0"],
            tokenProvider: tokenProvider
        )
    }

    func testDecodesTypedResponseAndBuildsRequest() async throws {
        let transport = StubTransport([.respond(statusCode: 200, body: #"{"id":42,"name":"Ada"}"#)])
        let client = makeClient(transport: transport)

        let user = try await client.send(
            Endpoint<User>(path: "users/42", query: [QueryItem("expand", "profile")])
        )

        XCTAssertEqual(user, User(id: 42, name: "Ada"))
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(
            requests[0].url?.absoluteString,
            "https://api.example.com/v1/users/42?expand=profile"
        )
        XCTAssertEqual(requests[0].httpMethod, "GET")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "X-App-Version"), "1.0")
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
    }

    func testJSONEndpointEncodesBodyAndContentType() async throws {
        let transport = StubTransport([.respond(statusCode: 201, body: #"{"id":7,"name":"Grace"}"#)])
        let client = makeClient(transport: transport)

        let user = try await client.send(
            Endpoint<User>.json(path: "users", body: CreateUser(name: "Grace"))
        )

        XCTAssertEqual(user.id, 7)
        let request = await transport.requests[0]
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(
            String(decoding: request.httpBody ?? Data(), as: UTF8.self),
            #"{"name":"Grace"}"#
        )
    }

    func testBearerTokenIsAttachedPerAttempt() async throws {
        let transport = StubTransport([
            .respond(statusCode: 500, body: "oops"),
            .respond(statusCode: 200, body: #"{"id":1,"name":"Ada"}"#),
        ])
        let client = makeClient(transport: transport, tokenProvider: { "secret-token" })

        _ = try await client.send(Endpoint<User>(path: "me"))

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "Authorization"),
                "Bearer secret-token"
            )
        }
    }

    func testServerErrorIsRetriedForIdempotentEndpoint() async throws {
        let transport = StubTransport([
            .respond(statusCode: 503, body: "unavailable"),
            .respond(statusCode: 200, body: #"{"id":1,"name":"Ada"}"#),
        ])
        let client = makeClient(transport: transport)

        let user = try await client.send(Endpoint<User>(path: "users/1"))

        XCTAssertEqual(user.name, "Ada")
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testClientErrorIsNotRetriedAndKeepsBody() async {
        let transport = StubTransport([.respond(statusCode: 404, body: #"{"error":"not found"}"#)])
        let client = makeClient(transport: transport)

        do {
            _ = try await client.send(Endpoint<User>(path: "users/404"))
            XCTFail("Expected APIError.http")
        } catch APIError.http(let statusCode, let body) {
            XCTAssertEqual(statusCode, 404)
            XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"error":"not found"}"#)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testPostIsNotRetriedByDefault() async {
        let transport = StubTransport([.respond(statusCode: 500, body: "oops")])
        let client = makeClient(transport: transport)

        do {
            _ = try await client.send(
                Endpoint<User>.json(path: "users", body: CreateUser(name: "Ada"))
            )
            XCTFail("Expected APIError.http")
        } catch APIError.http(let statusCode, _) {
            XCTAssertEqual(statusCode, 500)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1, "A POST must never be silently sent twice")
    }

    func testPostRetriesWhenEndpointOptsIn() async throws {
        let transport = StubTransport([
            .respond(statusCode: 500, body: "oops"),
            .respond(statusCode: 201, body: #"{"id":7,"name":"Grace"}"#),
        ])
        let client = makeClient(transport: transport)

        let user = try await client.send(
            Endpoint<User>.json(
                path: "users",
                body: CreateUser(name: "Grace"),
                isRetryable: true
            )
        )

        XCTAssertEqual(user.id, 7)
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testTransportFailureIsRetried() async throws {
        let transport = StubTransport([
            .fail("offline"),
            .respond(statusCode: 200, body: #"{"id":1,"name":"Ada"}"#),
        ])
        let client = makeClient(transport: transport)

        let user = try await client.send(Endpoint<User>(path: "users/1"))

        XCTAssertEqual(user.id, 1)
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testDecodingFailureIsNotRetried() async {
        let transport = StubTransport([.respond(statusCode: 200, body: #"{"unexpected":true}"#)])
        let client = makeClient(transport: transport)

        do {
            _ = try await client.send(Endpoint<User>(path: "users/1"))
            XCTFail("Expected APIError.decoding")
        } catch APIError.decoding {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testEmptyResponseAccepts204() async throws {
        let transport = StubTransport([.respond(statusCode: 204, body: "")])
        let client = makeClient(transport: transport)

        let response = try await client.send(
            Endpoint<EmptyResponse>(method: .delete, path: "users/1")
        )

        XCTAssertEqual(response, EmptyResponse())
    }

    func testDataResponsePassesThroughRawBody() async throws {
        let transport = StubTransport([.respond(statusCode: 200, body: "raw-bytes")])
        let client = makeClient(transport: transport)

        let data = try await client.send(Endpoint<Data>(path: "export"))

        XCTAssertEqual(String(decoding: data, as: UTF8.self), "raw-bytes")
    }

    func testRetryableClassification() {
        XCTAssertTrue(APIError.http(statusCode: 429, body: Data()).isRetryable)
        XCTAssertTrue(APIError.http(statusCode: 500, body: Data()).isRetryable)
        XCTAssertFalse(APIError.http(statusCode: 400, body: Data()).isRetryable)
        XCTAssertTrue(APIError.transport("offline").isRetryable)
        XCTAssertFalse(APIError.decoding("bad json").isRetryable)
        XCTAssertTrue(HTTPMethod.get.isIdempotent)
        XCTAssertFalse(HTTPMethod.post.isIdempotent)
    }
}
