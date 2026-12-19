import Darwin
import Foundation
import MCP
@preconcurrency import NIOCore
import Testing
@_spi(Testing) @_spi(ApplicationHostSupport) @testable import CodexReview
import CodexReviewMCPServer
import CodexReviewTesting

@Suite("MCP Streamable HTTP server")
@MainActor
struct CodexReviewMCPHTTPServerTests {
    @Test func sameClientWaitsThroughDeferredUpdateAndCompletesTwoQueuedCalls() async throws {
        let reviews = FakeCodexReviewBackend()
        let runs = (0..<3).map { CodexReviewBackendModel.Review.Run(
            threadID: "thread-\($0)", turnID: "turn-\($0)", reviewThreadID: "review-\($0)"
        ) }
        await reviews.scriptReviewRuns(runs)
        let owner = TestingMCPServerLifecycleOwner()
        let backend = TestingCodexReviewStoreBackend(reviewBackend: reviews, mcpServerLifecycle: owner)
        let store = CodexReviewStore.makeTestingStore(backend: backend)
        await store.start()
        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let first = Task { try await postJSONRPCData(
                endpoint: endpoint, key: key, bodyData: makeReviewStartBody(id: 2)
            ) }
            try await reviews.waitForStartReview(timeout: .seconds(2))
            var installs = 0
            let entered = AsyncGate()
            let release = AsyncGate()
            let update = Task { try await store.updateCodex(when: .afterCurrentReviews) {
                installs += 1
                await entered.open()
                await release.wait()
            } }
            try #require(await waitUntil(timeout: .seconds(2)) { store.codexUpdateState == .waitingForReviews })
            var queuedResponses = 0
            let second = Task {
                defer { queuedResponses += 1 }
                return try await postJSONRPCData(endpoint: endpoint, key: key, bodyData: makeReviewStartBody(id: 3))
            }
            let third = Task {
                defer { queuedResponses += 1 }
                return try await postJSONRPCData(endpoint: endpoint, key: key, bodyData: makeReviewStartBody(id: 4))
            }
            try #require(await waitUntil(timeout: .seconds(2)) { store.jobs.filter { $0.core.lifecycle.status == .queued }.count == 2 })
            let queuedIDs = Set(store.jobs.filter { $0.core.lifecycle.status == .queued }.map(\.id))
            await reviews.yield(.completedReview(summary: "Done", text: "No findings."), for: runs[0])
            let firstResult = try decodeJSON(from: try await first.value)
            #expect(firstResult.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "succeeded")
            await entered.wait()
            #expect(queuedResponses == 0)
            #expect(owner.stopCallCount == 0)
            await release.open()
            try await update.value
            try #require(await waitUntil(timeout: .seconds(2)) {
                queuedIDs.allSatisfy { store.job(id: $0)?.core.run.threadID != nil }
            })
            await reviews.yield(.completedReview(summary: "Done", text: "No findings."), for: runs[1])
            await reviews.yield(.completedReview(summary: "Done", text: "No findings."), for: runs[2])
            let results = try [decodeJSON(from: await second.value), decodeJSON(from: await third.value)]
            #expect(Set(results.compactMap { $0.value(for: ["result", "structuredContent", "jobId"]) as? String }) == queuedIDs)
            #expect(results.allSatisfy { $0.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "succeeded" })
            #expect(installs == 1)
            #expect(owner.preparedServers.count == 1)
            #expect(owner.activatedServers.count == 1)
        }
        await store.stop()
    }

    @Test func reviewStartRemainsPendingAcrossKitQueueWithoutClientResubmission() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "queued-job" })
        )
        store.suspendReviewStarts()
        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let body = try makeReviewStartBody(id: 2)
            var returned = false
            let request = Task {
                defer { returned = true }
                return try await postJSONRPCData(endpoint: endpoint, key: key, bodyData: body)
            }
            defer { request.cancel() }
            try #require(await waitUntil(timeout: .seconds(2)) {
                store.job(id: "queued-job")?.core.lifecycle.status == .queued
            })
            #expect(returned == false)
            #expect(store.activeJobIDs(for: CodexReviewMCP.ownerID(for: key)) == ["queued-job"])
            #expect(await backend.recordedCommands().contains { if case .startReview = $0 { true } else { false } } == false)
            store.resumeReviewStarts()
            try await backend.waitForStartReview(timeout: .seconds(2))
            await backend.yield(.completedReview(summary: "Done", text: "No findings."))
            let result = try decodeJSON(from: try await request.value)
            #expect(result.value(for: ["result", "structuredContent", "jobId"]) as? String == "queued-job")
            #expect(result.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "succeeded")
        }
    }

    @Test func streamableHTTPListsToolsWithoutDiscovery() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/list",
                ]
            )
            let toolNames = try #require(response.value(for: ["result", "tools"]) as? [[String: Any]])
                .compactMap { $0["name"] as? String }
            #expect(toolNames == ["review_start", "review_await", "review_read", "review_list", "review_cancel"])

            let tools = try #require(response.value(for: ["result", "tools"]) as? [[String: Any]])
            let reviewStart = try #require(tools.first { $0["name"] as? String == "review_start" })
            let schema = try #require(reviewStart["inputSchema"] as? [String: Any])
            let properties = try #require(schema["properties"] as? [String: Any])
            let target = try #require(properties["target"] as? [String: Any])
            let targetProperties = try #require(target["properties"] as? [String: Any])
            #expect(targetProperties.keys.contains("instructions"))

            let reviewRead = try #require(tools.first { $0["name"] as? String == "review_read" })
            let readSchema = try #require(reviewRead["inputSchema"] as? [String: Any])
            let readProperties = try #require(readSchema["properties"] as? [String: Any])
            #expect(readProperties["logOffset"] != nil)
            #expect(readProperties["logLimit"] != nil)
            let reviewAwait = try #require(tools.first { $0["name"] as? String == "review_await" })
            let awaitSchema = try #require(reviewAwait["inputSchema"] as? [String: Any])
            let awaitProperties = try #require(awaitSchema["properties"] as? [String: Any])
            #expect(awaitProperties["jobId"] != nil)
            #expect(awaitSchema["required"] as? [String] == ["jobId"])
            #expect(readSchema["required"] as? [String] == ["jobId"])
        }
    }

    @Test func discoveryNeedsNoSessionAndAdvertisesOnlyStatelessMCP() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let response = try await postJSONRPC(endpoint: endpoint, key: nil, body: [
            "jsonrpc": "2.0", "id": 1, "method": "server/discover",
        ])
        #expect(response.value(for: ["result", "supportedVersions"]) as? [String] == ["2026-07-28"])
        #expect(response.value(for: ["result", "resultType"]) as? String == "complete")
        #expect(response.value(for: ["result", "capabilities", "tools"]) != nil)
        #expect(response.value(for: ["result", "capabilities", "resources"]) != nil)

        let oldRequest = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 2, "method": "initialize",
            "params": [
                "protocolVersion": "2025-11-25", "capabilities": [:] as [String: Any],
                "clientInfo": ["name": "test", "version": "1"],
            ],
        ])
        let unsupported = try decodeJSON(from: await postJSONRPCData(
            endpoint: endpoint, key: nil, bodyData: oldRequest,
            headers: ["MCP-Protocol-Version": "2025-11-25"], expectedStatusCode: 400
        ))
        #expect(unsupported.value(for: ["error", "code"]) as? Int == -32022)
        for method in ["GET", "DELETE"] {
            var request = URLRequest(url: endpoint)
            request.httpMethod = method
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            let (_, response) = try await URLSession.shared.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            #expect(http.statusCode == 405)
            #expect(http.value(forHTTPHeaderField: "Allow") == "POST")
        }
        try await server.stop()
    }

    @Test func mismatchedToolHeaderAndMissingKeyCannotStartReviews() async throws {
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: FakeCodexReviewBackend())
        )
        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let body = try makeReviewStartBody(id: 1)
            let mismatch = try decodeJSON(from: await postJSONRPCData(
                endpoint: endpoint, key: UUID(), bodyData: body,
                headers: ["Mcp-Name": "review_list"], expectedStatusCode: 400
            ))
            #expect(mismatch.value(for: ["error", "code"]) as? Int == -32020)
            let missing = try decodeJSON(from: await postJSONRPCData(endpoint: endpoint, key: nil, bodyData: body))
            #expect(missing.value(for: ["result", "isError"]) as? Bool == true)
            #expect(store.jobs.isEmpty)
        }
    }

    @Test func toolsListMatchesStatelessContract() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/list",
                ]
            )
            let actualTools = try #require(response.value(for: ["result", "tools"]) as? [[String: Any]])
            let goldenURL = try #require(Bundle.module.url(
                forResource: "tools-list-2026-07-28",
                withExtension: "json"
            ))
            let goldenTools = try #require(
                JSONSerialization.jsonObject(with: Data(contentsOf: goldenURL)) as? [[String: Any]]
            )
            let publishedNames = [
                "review_start",
                "review_await",
                "review_read",
                "review_list",
                "review_cancel",
            ]

            #expect(goldenTools.compactMap { $0["name"] as? String } == publishedNames)
            #expect(actualTools.compactMap { $0["name"] as? String } == publishedNames)
            #expect(try canonicalJSON(actualTools) == canonicalJSON(goldenTools))
        }
    }

    @Test func streamableHTTPAllowsConfiguredHostDuringValidation() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "review.local", port: 9417)
        )
        let validators = await server.validators(port: 9417)
        let pipeline = StandardValidationPipeline(validators: validators)
        let context = HTTPValidationContext(method: "POST", supportedProtocolVersions: Set(Version.stateless))
        func request(host: String) -> HTTPRequest {
            HTTPRequest(method: "POST", headers: [
                HTTPHeaderName.host: host,
                HTTPHeaderName.accept: "application/json, text/event-stream",
                HTTPHeaderName.contentType: "application/json",
                HTTPHeaderName.protocolVersion: "2026-07-28",
            ])
        }
        let response = await pipeline.validate(request(host: "review.local:9417"), context: context)
        let denied = await pipeline.validate(request(host: "other.local:9417"), context: context)

        #expect(response == nil)
        #expect(denied?.statusCode == 421)
    }

    private func canBindLoopback(_ host: String) async throws -> Bool {
        do {
            try await CodexReviewMCPHTTPServer.checkBind(configuration: .init(host: host, port: 0))
            return true
        } catch let error as IOError where error.errnoCode == EAFNOSUPPORT || error.errnoCode == EADDRNOTAVAIL {
            return false
        }
    }

    @Test func localhostServesBothLoopbacksOnOnePortAndReleasesBoth() async throws {
        let server = makeHTTPServer(configuration: .init(port: 0))
        try await server.start()
        let port = try #require(await server.url.port)
        do {
            for host in ["127.0.0.1", "::1"] {
                guard try await canBindLoopback(host) else { continue }
                let address = host == "::1" ? "[::1]" : host
                let endpoint = try #require(URL(string: "http://\(address):\(port)/mcp"))
                let data = try await postJSONRPCData(
                    endpoint: endpoint, key: UUID(), bodyData: makeToolsListBody(id: 1)
                )
                #expect(try decodeJSON(from: data)["result"] != nil)
            }
        } catch {
            try await server.stop()
            throw error
        }
        try await server.stop()
        try await CodexReviewMCPHTTPServer.checkBind(configuration: .init(port: port))
    }

    @Test func localhostRollsBackIPv4WhenIPv6IsInUse() async throws {
        guard try await canBindLoopback("::1"), try await canBindLoopback("127.0.0.1") else { return }
        let ipv6 = makeHTTPServer(configuration: .init(host: "::1", port: 0))
        try await ipv6.start()
        let port = try #require(await ipv6.url.port)
        let configuration = CodexReviewMCPHTTPServer.Configuration(port: port)
        let expected = CodexReviewMCPHTTPServer.Error.addressInUse(host: "localhost", port: port)
        await #expect(throws: expected) {
            try await CodexReviewMCPHTTPServer.checkBind(configuration: configuration)
        }
        let server = makeHTTPServer(configuration: configuration)
        await #expect(throws: expected) { try await server.start() }
        try await ipv6.stop()
        try await CodexReviewMCPHTTPServer.checkBind(configuration: configuration)
    }

    @Test func streamableHTTPClassifiesAddressInUseBindError() {
        let configuration = CodexReviewMCPHTTPServer.Configuration(
            host: "127.0.0.1",
            port: 54321
        )
        let error = IOError(errnoCode: EADDRINUSE, reason: "bind")

        let classified = CodexReviewMCPHTTPServer.Error.classifyStartError(
            error,
            configuration: configuration
        )

        #expect((classified as? CodexReviewMCPHTTPServer.Error) == .addressInUse(
            host: "127.0.0.1",
            port: 54321
        ))
    }

    @Test func startingGenerationAdmissionCloseCannotBeReopened() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        await server.holdNextStartCompletionForTesting()

        let startTask = Task {
            try await server.start()
        }
        await server.waitUntilStartCompletionIsHeldForTesting()
        let closeAdmissionTask = Task {
            await server.closeAdmission()
        }
        await server.waitUntilStartingGenerationAdmissionIsClosedForTesting()

        #expect(await server.url.port == 0)
        await server.releaseStartCompletionForTesting()
        await #expect(throws: CancellationError.self) {
            try await startTask.value
        }
        await closeAdmissionTask.value
        #expect(await server.currentGenerationIDForTesting() == nil)
        #expect(await server.url.port == 0)

        try await server.start()
        #expect(await server.currentGenerationIDForTesting() == 2)
        #expect(await server.url.port != 0)
        try await server.stop()
    }

    @Test func listenerGenerationConcurrentStopAndRestartJoinOneTeardown() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        await server.holdNextStartCompletionForTesting()
        let firstStart = Task {
            try await server.start()
        }
        await server.waitUntilStartCompletionIsHeldForTesting()
        await server.holdNextJoinedStartCompletionForTesting()
        let joinedStart = Task {
            try await server.start()
        }
        await server.waitUntilJoinedStartCompletionIsHeldForTesting()
        await server.releaseStartCompletionForTesting()
        try await firstStart.value
        let firstURL = await server.url
        let firstGeneration = await server.currentGenerationIDForTesting()
        await server.holdNextStopCompletionForTesting()

        let firstStop = Task {
            try await server.stop()
        }
        await server.waitUntilStopCompletionIsHeldForTesting()
        await server.releaseJoinedStartCompletionForTesting()
        try await joinedStart.value
        let secondStop = Task {
            try await server.stop()
        }
        let restart = Task {
            try await server.start()
        }
        await server.waitUntilStopJoinsStoppingGenerationForTesting()
        await server.waitUntilStartJoinsStoppingGenerationForTesting()

        #expect(await server.url == firstURL)
        await server.releaseStopCompletionForTesting()
        try await firstStop.value
        try await secondStop.value
        try await restart.value

        #expect(firstGeneration == 1)
        #expect(await server.currentGenerationIDForTesting() == 2)
        #expect(await server.url.port != 0)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
        try await server.stop()
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 2)
    }

    @Test func listenerGenerationStopFailureIsRetainedAndReplayed() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        try await server.start()
        await server.injectNextListenerCloseFailureForTesting("injected listener close failure")
        await server.injectNextEventLoopGroupShutdownFailureForTesting("injected group shutdown failure")

        let firstError = try #require(await lifecycleError {
            try await server.stop()
        })
        let replayedError = try #require(await lifecycleError {
            try await server.stop()
        })

        #expect(firstError == .init(
            first: .init(resource: .listener, message: "injected listener close failure"),
            additional: [
                .init(resource: .eventLoopGroup, message: "injected group shutdown failure"),
            ]
        ))
        #expect(replayedError == firstError)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
        await #expect(throws: CodexReviewMCPHTTPServer.LifecycleError.self) {
            try await server.start()
        }
    }

    @Test func concurrentStopsJoinTheSameListenerFailureResult() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        try await server.start()
        await server.holdNextStopCompletionForTesting()
        await server.injectNextListenerCloseFailureForTesting("joined listener failure")

        let firstStop = Task {
            await lifecycleError {
                try await server.stop()
            }
        }
        await server.waitUntilStopCompletionIsHeldForTesting()
        let joinedStop = Task {
            await lifecycleError {
                try await server.stop()
            }
        }
        await server.waitUntilStopJoinsStoppingGenerationForTesting()
        await server.releaseStopCompletionForTesting()

        let expected = CodexReviewMCPHTTPServer.LifecycleError(
            first: .init(resource: .listener, message: "joined listener failure")
        )
        #expect(await firstStop.value == expected)
        #expect(await joinedStop.value == expected)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func runningGenerationAdmissionCloseIsRetainedByStop() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        try await server.start()
        let runningURL = await server.url
        await server.injectNextListenerCloseFailureForTesting("injected admission close failure")

        await server.closeAdmission()

        #expect(await server.url == runningURL)
        await #expect(throws: CancellationError.self) {
            try await server.start()
        }
        let firstError = try #require(await lifecycleError {
            try await server.stop()
        })
        let replayedError = try #require(await lifecycleError {
            try await server.stop()
        })
        #expect(firstError == .init(
            first: .init(resource: .listener, message: "injected admission close failure")
        ))
        #expect(replayedError == firstError)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func portZeroPublishesOneStableActualURLPerListenerGeneration() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )

        #expect(await server.url.port == 0)
        await server.holdNextStartCompletionForTesting()
        let firstStart = Task {
            try await server.start()
        }
        await server.waitUntilStartCompletionIsHeldForTesting()
        let joinedStart = Task {
            try await server.start()
        }
        await server.waitUntilStartJoinsStartingGenerationForTesting()
        await server.releaseStartCompletionForTesting()
        try await firstStart.value
        try await joinedStart.value
        let firstURL = await server.url
        #expect(firstURL.port != 0)
        #expect(await server.url == firstURL)
        #expect(await server.currentGenerationIDForTesting() == 1)
        try await server.stop()
        #expect(await server.url.port == 0)

        try await server.start()
        let secondURL = await server.url
        #expect(secondURL.port != 0)
        #expect(await server.url == secondURL)
        #expect(await server.currentGenerationIDForTesting() == 2)
        try await server.stop()
    }

    @Test func slowFirstPOSTKeepsPipelinedSecondMutationOutsideAdmission() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            let first = try makeReviewStartBody(id: 2)
            let second = try makeReviewStartBody(id: 3)

            await server.holdNextResponseEndWriteForTesting()
            try await connection.send(
                rawHTTPRequest(
                    endpoint: endpoint,
                    key: key,
                    headers: [("Connection", "close")],
                    body: first
                )
                    + rawHTTPRequest(endpoint: endpoint, key: key, body: second)
            )
            do {
                try await backend.waitForStartReview(timeout: .seconds(2))
            } catch {
                await server.releaseResponseEndWriteForTesting()
                throw error
            }
            let snapshot = await server.networkResourceSnapshotForTesting()
            await server.releaseResponseEndWriteForTesting()
            await backend.yield(.completedReview(summary: "Done", text: "review text"))
            #expect(snapshot?.connections.flatMap(\.requests).count == 1)
            #expect(await backend.recordedCommands().filter {
                if case .startReview = $0 { true } else { false }
            }.count == 1)

            let head = try await connection.readResponseHead()
            #expect(head.contains(" 200 "))
            let length = try #require(head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length: ") }
                .flatMap { Int($0.dropFirst("content-length: ".count)) })
            let responseBody = try await connection.readUntilEOF()
            #expect(try decodeJSON(from: responseBody.prefix(length))["id"] as? Int == 2)
        }
    }

    @Test func subscriptionKeepsSameConnectionPOSTOutsideAdmission() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            let subscription = try rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: makeSubscriptionBody()
            )
            let post = try rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: makeReviewStartBody(id: 2)
            )

            try await connection.send(subscription + post)
            #expect(try await connection.readResponseHead().contains(" 200 "))

            let snapshot = try #require(await server.networkResourceSnapshotForTesting())
            #expect(snapshot.connections.flatMap(\.requests).count == 1)
            #expect(await backend.recordedCommands().isEmpty)
        }
    }

    @Test func sameClientDifferentConnectionsRemainParallel() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let streamConnection = try await RawHTTPConnection.connect(to: endpoint)
            defer { streamConnection.close() }
            try await streamConnection.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: makeSubscriptionBody()
            ))
            #expect(try await streamConnection.readResponseHead().contains(" 200 "))

            async let response = postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: makeReviewStartBody(id: 2)
            )
            try await backend.waitForStartReview(timeout: .seconds(2))
            await backend.yield(.completedReview(summary: "Done", text: "review text"))
            _ = try await response

            #expect(await backend.recordedCommands().contains {
                if case .startReview = $0 { true } else { false }
            })
        }
    }

    @Test func nonKeepAliveRequestRejectsPipelinedMutationBeforeDomainAdmission() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            let first = try rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [("Connection", "close")],
                body: makeToolsListBody(id: 2)
            )
            let mutation = try rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: makeReviewStartBody(id: 3)
            )

            try await connection.send(first + mutation)
            #expect(try await connection.readResponseHead().contains(" 200 "))
            _ = try await connection.readUntilEOF()

            #expect(await backend.recordedCommands().isEmpty)
        }
    }

    @Test func oneConnectionOwnsOnlyOneOfManyPipelinedRequests() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            var requests = try rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: makeSubscriptionBody()
            )
            for id in 2..<34 {
                requests += try rawHTTPRequest(
                    endpoint: endpoint,
                    key: key,
                    body: makeToolsListBody(id: id)
                )
            }

            try await connection.send(requests)
            #expect(try await connection.readResponseHead().contains(" 200 "))

            let snapshot = try #require(await server.networkResourceSnapshotForTesting())
            #expect(snapshot.connections.flatMap(\.requests).count == 1)
        }
    }

    @Test func requestBodyLimitAcceptsNAndRejectsKnownAndChunkedNPlusOne() async throws {
        let limit = 512
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let configuration = CodexReviewMCPHTTPServer.Configuration(
            host: "127.0.0.1",
            port: 0,
            maximumRequestBodyBytes: limit
        )

        try await withHTTPServer(store: store, configuration: configuration) { server in
            let endpoint = await server.url
            let key = UUID()
            var exactBody = try makeToolsListBody(id: 2)
            exactBody.append(Data(repeating: 0x20, count: limit - exactBody.count))

            let exact = try await RawHTTPConnection.connect(to: endpoint)
            try await exact.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                body: exactBody
            ))
            #expect(try await exact.readResponseHead().contains(" 200 "))
            exact.close()

            let knownTooLarge = try await RawHTTPConnection.connect(to: endpoint)
            try await knownTooLarge.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [
                    ("Content-Length", "\(limit + 1)"),
                    ("Expect", "100-continue"),
                ]
            ))
            let knownHead = try await knownTooLarge.readResponseHead()
            #expect(knownHead.contains(" 413 "))
            #expect(knownHead.lowercased().contains("connection: close"))
            _ = try await knownTooLarge.readUntilEOF()
            knownTooLarge.close()

            let largerThanInt = try await RawHTTPConnection.connect(to: endpoint)
            try await largerThanInt.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [("Content-Length", "9223372036854775808")]
            ))
            #expect(try await largerThanInt.readResponseHead().contains(" 413 "))
            _ = try await largerThanInt.readUntilEOF()
            largerThanInt.close()

            let chunked = try await RawHTTPConnection.connect(to: endpoint)
            var chunkedBody = Data("\(String(limit, radix: 16))\r\n".utf8)
            chunkedBody.append(Data(repeating: 0x61, count: limit))
            chunkedBody.append(Data("\r\n1\r\nb\r\n".utf8))
            try await chunked.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [("Transfer-Encoding", "chunked")],
                body: chunkedBody
            ))
            let chunkedHead = try await chunked.readResponseHead()
            #expect(chunkedHead.contains(" 413 "))
            #expect(chunkedHead.lowercased().contains("connection: close"))
            _ = try await chunked.readUntilEOF()
            chunked.close()
        }
    }

    @Test func expectContinueUsesTheStandardPipelineBeforeReadingTheBody() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let body = try makeToolsListBody(id: 2)
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            try await connection.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [
                    ("Content-Length", "\(body.count)"),
                    ("Expect", "100-continue"),
                    ("Connection", "close"),
                ]
            ))

            #expect(try await connection.readResponseHead().contains(" 100 "))
            try await connection.send(body)
            #expect(try await connection.readResponseHead().contains(" 200 "))
            _ = try await connection.readUntilEOF()

            let unsupported = try await RawHTTPConnection.connect(to: endpoint)
            try await unsupported.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [
                    ("Content-Length", "\(body.count)"),
                    ("Expect", "custom-expectation"),
                ]
            ))
            #expect(try await unsupported.readResponseHead().contains(" 417 "))
            _ = try await unsupported.readUntilEOF()
            unsupported.close()

            let http10 = try await RawHTTPConnection.connect(to: endpoint)
            try await http10.send(rawHTTPRequest(
                endpoint: endpoint,
                version: "HTTP/1.0",
                key: key,
                headers: [
                    ("Content-Length", "\(body.count)"),
                    ("Expect", "100-continue"),
                ],
                body: body
            ))
            let http10Head = try await http10.readResponseHead()
            #expect(http10Head.contains(" 200 "))
            #expect(http10Head.contains(" 100 ") == false)
            _ = try await http10.readUntilEOF()
            http10.close()
        }
    }

    @Test func stopCancelsAHeadAdmittedBodyReceipt() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let body = try makeToolsListBody(id: 2)
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            try await connection.send(rawHTTPRequest(
                endpoint: endpoint,
                key: key,
                headers: [
                    ("Content-Length", "\(body.count)"),
                    ("Expect", "100-continue"),
                ]
            ))
            #expect(try await connection.readResponseHead().contains(" 100 "))
            #expect(try #require(await server.networkResourceSnapshotForTesting())
                .connections.flatMap(\.requests).count == 1)

            try await server.stop()

            _ = try await connection.readUntilEOF()
            #expect(await server.currentGenerationIDForTesting() == nil)
        }
    }

    @Test func closingSubscriptionReleasesRequestWithoutClosingListener() async throws {
        let server = makeHTTPServer(configuration: .init(host: "127.0.0.1", port: 0, keepAliveInterval: .milliseconds(10)))
        try await server.start()
        let endpoint = await server.url
        let connection = try await RawHTTPConnection.connect(to: endpoint)
        try await connection.send(rawHTTPRequest(endpoint: endpoint, key: nil, body: makeSubscriptionBody()))
        let head = try await connection.readResponseHead()
        try #require(head.lowercased().contains("text/event-stream"))
        let acknowledgement = try await connection.readUntil(Data("\n\n".utf8))
        #expect(String(decoding: acknowledgement, as: UTF8.self).contains("notifications/subscriptions/acknowledged"))
        let heartbeat = try await connection.readUntil(Data("\n\n".utf8))
        #expect(String(decoding: heartbeat, as: UTF8.self).contains(": keep-alive"))
        connection.reset()
        #expect(await waitUntil(timeout: .seconds(2)) {
            await server.networkResourceSnapshotForTesting()?.connections.flatMap(\.requests).isEmpty == true
        })
        try await server.stop()
    }

    @Test func finiteRequestBeginsItsDomainWorkAfterDrainStarts() async throws {
        let server = makeHTTPServer()
        try await server.start()
        do {
            let endpoint = await server.url
            let key = UUID()
            await server.holdNextRequestHandoffForTesting()
            let response = Task {
                try await postJSONRPCData(
                    endpoint: endpoint,
                    key: key,
                    bodyData: makeJSONBody([
                        "jsonrpc": "2.0", "id": 71, "method": "tools/call", "params": ["name": "review_list"],
                    ])
                )
            }
            await server.waitUntilRequestHandoffIsHeldForTesting()

            let stop = Task { try await server.stop() }
            #expect(await server.waitForNetworkCloseWaiterRegistrationForTesting() == .registered)
            let draining = try #require(await server.networkResourceSnapshotForTesting()?
                .connections.flatMap(\.requests).first)
            #expect(draining.shutdownDisposition == .finiteResponse)
            #expect(draining.pendingDomainWorkCount == 0)
            #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)

            await server.releaseRequestHandoffForTesting()
            #expect(try decodeJSON(from: try await response.value)["id"] as? Int == 71)
            try await stop.value
            #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
        } catch {
            await server.releaseRequestHandoffForTesting()
            try? await server.stop()
            throw error
        }
    }

    @Test func finiteResponseEndWriteBlocksStopUntilCompleteResult() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let key = UUID()
        await server.holdNextResponseEndWriteForTesting()
        let response = Task {
            try await postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: makeToolsListBody(id: 72)
            )
        }
        await server.waitUntilResponseEndWriteIsHeldForTesting()

        let stop = Task { try await server.stop() }
        #expect(await server.waitForNetworkCloseWaiterRegistrationForTesting() == .registered)
        let pending = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first)
        #expect(pending.shutdownDisposition == .finiteResponse)
        #expect(pending.responseEnd == .pending)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)

        await server.releaseResponseEndWriteForTesting()
        #expect(try decodeJSON(from: try await response.value)["id"] as? Int == 72)
        try await stop.value
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func finiteWriterFinalizationBlocksStopUntilResponseEndAcknowledgement() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let key = UUID()
        await server.holdNextWriterFinalizationForTesting()
        let response = Task {
            try await postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: makeToolsListBody(id: 73)
            )
        }
        await server.waitUntilWriterFinalizationIsHeldForTesting()

        let stop = Task { try await server.stop() }
        #expect(await server.waitForNetworkCloseWaiterRegistrationForTesting() == .registered)
        let pending = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first)
        #expect(pending.shutdownDisposition == .finiteResponse)
        #expect(pending.responseEnd == .pending)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)

        await server.releaseWriterFinalizationForTesting()
        #expect(try decodeJSON(from: try await response.value)["id"] as? Int == 73)
        try await stop.value
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func sanitizedIdentityFiniteDomainWorkCompletesBeforeShutdown() async throws {
        let backend = FakeCodexReviewBackend()
        let cleanupRelease = AsyncGate()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-domain" })
        )
        let server = CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: .init(host: "127.0.0.1", port: 0)
        )
        try await server.start()
        let endpoint = await server.url
        let key = UUID()
        let running = try await store.startReview(
            sessionID: CodexReviewMCP.ownerID(for: key),
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
            waitTimeout: .zero
        )
        await backend.waitForStartReview()
        await backend.holdCleanupReview(with: cleanupRelease)

        let response = Task {
            try await postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: try makeJSONBody([
                    "jsonrpc": "2.0",
                    "id": 41,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": ["jobId": running.jobID],
                    ],
                ], progressToken: "cancel-progress"),
                headers: ["x-cOdExReViEw-ReQuEsT-oPeRaTiOn": "client-spoof"]
            )
        }
        try await backend.waitForInterruptReview(timeout: .seconds(2))
        await backend.yield(.cancelled("cancel finite POST"))
        await backend.waitForCleanupReview()

        let stop = Task { try await server.stop() }
        #expect(await server.waitForNetworkCloseWaiterRegistrationForTesting() == .registered)
        let pending = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first { $0.pendingDomainWorkCount == 1 })
        #expect(pending.shutdownDisposition == .finiteResponse)
        #expect(pending.responseEnd == .pending)
        #expect(pending.terminalCause == nil)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)

        await cleanupRelease.open()
        let messages = try decodeEvents(from: await response.value)
        #expect(messages.first?.value(for: ["params", "progressToken"]) as? String == "cancel-progress")
        #expect(messages.last?["id"] as? Int == 41)
        #expect(messages.last?.value(for: ["result", "structuredContent", "cancelled"]) as? Bool == true)
        try await stop.value
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func subscriptionWaitsForEachWriteAndStopsBeforeEventLoopShutdown() async throws {
        let server = makeHTTPServer(configuration: .init(host: "127.0.0.1", port: 0, keepAliveInterval: .milliseconds(10)))
        try await server.start()
        let endpoint = await server.url
        let connection = try await RawHTTPConnection.connect(to: endpoint)
        defer { connection.close() }
        await server.holdNextResponseBodyWriteForTesting()
        try await connection.send(rawHTTPRequest(
            endpoint: endpoint,
            key: nil,
            headers: [("Mcp-Method", "subscriptions/listen \t")],
            body: makeSubscriptionBody()
        ))
        let head = try await connection.readResponseHead()
        try #require(head.lowercased().contains("text/event-stream"))
        await server.waitUntilResponseBodyWriteIsHeldForTesting()
        let subscription = await server.networkResourceSnapshotForTesting()?.connections.flatMap(\.requests).first
        #expect(await server.responseSourceReadCountForTesting() == 1)
        await server.releaseResponseBodyWriteForTesting()
        try #require(subscription?.shutdownDisposition == .closeable)
        _ = try await connection.readUntil(Data(": keep-alive\n\n".utf8))
        #expect(await server.responseSourceReadCountForTesting() >= 2)
        await server.holdNextWriterCompletionForTesting()
        let stop = Task { try await server.stop() }
        await server.waitUntilWriterCompletionIsHeldForTesting()
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)
        await server.releaseWriterCompletionForTesting()
        try await stop.value
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func closingInputAfterPOSTStillDeliversTheReply() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let connection = try await RawHTTPConnection.connect(to: endpoint)
        defer { connection.close() }
        await server.holdNextRequestHandoffForTesting()
        try await connection.send(rawHTTPRequest(endpoint: endpoint, key: nil, body: makeToolsListBody(id: 31)))
        await server.waitUntilRequestHandoffIsHeldForTesting()
        try connection.finishSending()
        let isDraining = await waitUntil(timeout: .seconds(2)) {
            await server.networkResourceSnapshotForTesting()?.connections.first?.phase == .draining(.peerClosed)
        }
        await server.releaseRequestHandoffForTesting()
        #expect(isDraining)
        #expect(try await connection.readResponseHead().contains(" 200 "))
        #expect(try decodeJSON(from: await connection.readUntilEOF())["id"] as? Int == 31)
        try await server.stop()
    }

    @Test func loneNonPersistentRequestsSendCompleteResponseThenEOF() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let key = UUID()
        for (version, connectionHeader, id) in [
            ("HTTP/1.0", Optional<String>.none, 32),
            ("HTTP/1.1", Optional("close"), 33),
        ] {
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            try await connection.send(rawHTTPRequest(
                endpoint: endpoint,
                version: version,
                key: key,
                headers: connectionHeader.map { [("Connection", $0)] } ?? [],
                body: makeToolsListBody(id: id)
            ))
            let head = try await connection.readResponseHead()
            let body = try await connection.readUntilEOF()
            connection.close()
            #expect(head.contains(" 200 "))
            #expect(try decodeJSON(from: body)["id"] as? Int == id)
            #expect(head.lowercased().contains("content-length: \(body.count)"))
        }
        try await server.stop()
    }

    @Test func acknowledgedResponseEndWinsConcurrentStop() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        let key = UUID()
        await server.holdNextResponseEndAcknowledgementForTesting()
        let response = Task {
            try await postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: makeToolsListBody(id: 34)
            )
        }
        await server.waitUntilResponseEndAcknowledgementIsHeldForTesting()
        let before = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first)
        #expect(before.responseEnd == .acknowledged)
        #expect(before.terminalCause == nil)

        let stop = Task { try await server.stop() }
        #expect(await server.waitForNetworkCloseWaiterRegistrationForTesting() == .registered)
        #expect(await server.networkResourceSnapshotForTesting()?.phase == .draining(.serverStop))
        let after = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first)
        #expect(after.responseEnd == .acknowledged)
        #expect(after.terminalCause == nil)
        await server.releaseResponseEndAcknowledgementForTesting()
        _ = try? await response.value
        try await stop.value
    }

    @Test(arguments: [true, false])
    func disconnectEndsWaitButLeavesAcceptedJobAvailableToItsOwner(reset: Bool) async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-live" })
        )
        let configuration = CodexReviewMCPHTTPServer.Configuration(
            host: "127.0.0.1", port: 0, boundedReviewWaitDuration: .seconds(5)
        )
        try await withHTTPServer(store: store, configuration: configuration) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            try await connection.send(rawHTTPRequest(endpoint: endpoint, key: key, body: makeReviewStartBody(id: 2)))
            defer { connection.close() }
            try await backend.waitForStartReview(timeout: .seconds(2))
            if reset {
                connection.reset()
            } else {
                store.storeWorkRegistry.closeReviewAdmission()
                try connection.finishSending()
            }
            let replied = await waitUntil(timeout: .seconds(2)) {
                await server.networkResourceSnapshotForTesting()?.connections.flatMap(\.requests).isEmpty == true
            }
            if !reset { store.storeWorkRegistry.openReviewAdmission() }
            if !replied { await backend.yield(.completedReview(summary: "Done", text: "No findings.")) }
            try #require(replied)
            if !reset {
                #expect(try await connection.readResponseHead().contains(" 200 "))
                let reply = try decodeJSON(from: await connection.readUntilEOF())
                #expect(reply.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-live")
                #expect(reply.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "running")
            }
            let list: [String: Any] = [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "review_list", "arguments": [:] as [String: Any]],
            ]
            let other = try await postJSONRPC(endpoint: endpoint, key: UUID(), body: list)
            #expect((other.value(for: ["result", "structuredContent", "items"]) as? [[String: Any]])?.isEmpty == true)
            let owned = try await postJSONRPC(endpoint: endpoint, key: key, body: list)
            let jobs = try #require(owned.value(for: ["result", "structuredContent", "items"]) as? [[String: Any]])
            #expect(jobs.first?["jobId"] as? String == "job-live")
            #expect(jobs.first?.value(for: ["lifecycle", "status"]) as? String == "running")
            await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        }
    }

    @Test(arguments: [false, true])
    func pipelinedRequestReceivesReplyAfterPendingReviewSnapshot(fragmented: Bool) async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let configuration = CodexReviewMCPHTTPServer.Configuration(
            host: "127.0.0.1", port: 0, boundedReviewWaitDuration: .seconds(10)
        )
        try await withHTTPServer(store: store, configuration: configuration) { server in
            let endpoint = await server.url
            let key = UUID()
            let connection = try await RawHTTPConnection.connect(to: endpoint)
            defer { connection.close() }
            let first = try rawHTTPRequest(endpoint: endpoint, key: key, body: makeReviewStartBody(id: 1))
            let second = try rawHTTPRequest(
                endpoint: endpoint, key: key,
                headers: fragmented ? [("X-Padding", String(repeating: "x", count: 70 * 1024))] : [],
                body: makeToolsListBody(id: 2)
            )
            if fragmented {
                try await connection.send(first)
                try await backend.waitForStartReview(timeout: .seconds(2))
                try await connection.send(second)
            } else {
                try await connection.send(first + second)
            }
            try connection.finishSending()
            let responses = try await connection.readUntilEOF()
            let text = String(decoding: responses, as: UTF8.self)
            let parts = text.components(separatedBy: "HTTP/1.1 200 OK").dropFirst()
            let results = try parts.map { part in
                let payload = try #require(part.components(separatedBy: "\r\n\r\n").last)
                return try decodeJSON(from: Data(payload.utf8))
            }
            #expect(results.compactMap { $0["id"] as? Int } == [1, 2])
            #expect(results.first?.value(for: ["result", "structuredContent", "jobId"]) != nil)
            #expect(results.last?.value(for: ["result", "tools"]) != nil)
            await backend.yield(.completedReview(summary: "Done", text: "No findings."))
        }
    }

    @Test func heldResponseEndWriteDoesNotBlockAnotherConnection() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        await server.holdNextResponseEndWriteForTesting()
        let first = try await RawHTTPConnection.connect(to: endpoint)
        let second = try await RawHTTPConnection.connect(to: endpoint)
        defer {
            first.close()
            second.close()
        }
        let request = try rawHTTPRequest(
            endpoint: endpoint,
            key: nil,
            headers: [("Connection", "close")],
            body: makeToolsListBody(id: 36)
        )
        try await first.send(request)
        await server.waitUntilResponseEndWriteIsHeldForTesting()

        do {
            try await second.send(request)
            #expect(try await second.readResponseHead().contains(" 200 "))
            _ = try await second.readUntilEOF()
            await server.releaseResponseEndWriteForTesting()
            #expect(try await first.readResponseHead().contains(" 200 "))
            _ = try await first.readUntilEOF()
            try await server.stop()
        } catch {
            await server.releaseResponseEndWriteForTesting()
            try? await server.stop()
            throw error
        }
    }

    @Test func nonStreamRequestRemainsOwnedUntilFinalEndWrite() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let endpoint = await server.url
        await server.holdNextResponseEndWriteForTesting()
        let connection = try await RawHTTPConnection.connect(to: endpoint)
        try await connection.send(rawHTTPRequest(
            endpoint: endpoint,
            key: nil,
            body: makeToolsListBody(id: 36)
        ))
        await server.waitUntilResponseEndWriteIsHeldForTesting()
        let pending = try #require(await server.networkResourceSnapshotForTesting()?
            .connections.flatMap(\.requests).first)
        #expect(pending.responseEnd == .pending)
        await server.releaseResponseEndWriteForTesting()
        #expect(await waitUntil(timeout: .seconds(2)) {
            await server.networkResourceSnapshotForTesting()?.connections
                .flatMap(\.requests).isEmpty == true
        })
        #expect(try await connection.readResponseHead().contains(" 200 "))
        connection.close()
        try await server.stop()
    }

    @Test func acceptedChildCloseAcknowledgementPrecedesEventLoopShutdown() async throws {
        let server = makeHTTPServer()
        try await server.start()
        let connection = try await RawHTTPConnection.connect(to: await server.url)
        await server.holdNextStopCompletionForTesting()
        let stop = Task { try await server.stop() }
        await server.waitUntilStopCompletionIsHeldForTesting()
        _ = try await connection.readUntilEOF()
        #expect(await server.networkResourceSnapshotForTesting()?.isClosed == true)
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 0)
        await server.releaseStopCompletionForTesting()
        try await stop.value
        connection.close()
        #expect(await server.eventLoopGroupShutdownCountForTesting() == 1)
    }

    @Test func streamableHTTPCallsReviewStartWithCustomTarget() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let requestBody = try makeJSONBody([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": [
                    "name": "review_start",
                    "arguments": [
                        "sessionID": "session-1",
                        "cwd": "/tmp/project",
                        "target": [
                            "type": "custom",
                            "instructions": "Focus on test coverage.",
                        ],
                    ],
                ],
            ])
            async let responseData = postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: requestBody
            )
            await backend.yield(.completedReview(summary: "Done", text: "review text"))
            let resolved = try decodeJSON(from: try await responseData)

            #expect(resolved.value(for: ["result", "isError"]) == nil)
            #expect(resolved.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-1")
            #expect(resolved.value(for: ["result", "structuredContent", "jobID"]) == nil)
            #expect(resolved.value(for: ["result", "structuredContent", "logs"]) == nil)
            #expect(resolved.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "succeeded")
            #expect(resolved.value(for: ["result", "structuredContent", "lifecycle", "terminal", "kind"]) as? String == "completed")
            #expect(resolved.value(for: ["result", "structuredContent", "output", "review"]) as? String == "review text")
            let commands = await backend.recordedCommands()
            #expect(commands.contains(.startReview(.init(
                jobID: "job-1",
                sessionID: CodexReviewMCP.ownerID(for: key),
                request: .init(cwd: "/tmp/project", target: .custom(instructions: "Focus on test coverage."))
            ))))
        }
    }

    @Test(arguments: [true, false])
    func streamableHTTPBoundsReviewStartAndContinuesWithReviewAwait(acceptsSSE: Bool) async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )
        let configuration = CodexReviewMCPHTTPServer.Configuration(
            port: 0,
            keepAliveInterval: nil,
            boundedReviewWaitDuration: .milliseconds(50)
        )

        try await withHTTPServer(store: store, configuration: configuration) { server in
            let endpoint = await server.url
            let key = UUID()
            let requestBody = try makeJSONBody([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": [
                    "name": "review_start",
                    "arguments": [
                        "cwd": "/tmp/project",
                        "target": ["type": "uncommittedChanges"],
                    ],
                ],
            ], progressToken: "review-progress")
            async let responseData = postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: requestBody,
                headers: ["Accept": "application/json, TEXT/EVENT-STREAM;profile=\"a,b;q=0\";q=\(acceptsSSE ? "0.8" : "0")"],
                timeoutInterval: 2
            )
            let running: [String: Any]
            if acceptsSSE {
                let messages = try decodeEvents(from: await responseData)
                #expect(messages.first?["method"] as? String == "notifications/progress")
                #expect(messages.first?.value(for: ["params", "progressToken"]) as? String == "review-progress")
                running = try #require(messages.last)
            } else {
                running = try decodeJSON(from: await responseData)
            }

            #expect(running.value(for: ["result", "isError"]) == nil)
            #expect(running.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-1")
            #expect(running.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "running")
            #expect(running.value(for: ["result", "structuredContent", "lifecycle", "terminal"]) is NSNull)
            #expect(running.value(for: ["result", "structuredContent", "logs"]) == nil)
            #expect(running.value(for: ["result", "structuredContent", "rawLogText"]) == nil)
            #expect(running.value(for: ["result", "structuredContent", "nextAction", "tool"]) as? String == "review_await")

            await backend.yield(.completedReview(summary: "Done", text: "review text"))
            let awaited = try await postJSONRPC(
                endpoint: endpoint,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": [
                        "name": "review_await",
                        "arguments": [
                            "jobId": "job-1",
                        ],
                    ],
                ]
            )

            #expect(awaited.value(for: ["result", "isError"]) == nil)
            #expect(awaited.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "succeeded")
            #expect(awaited.value(for: ["result", "structuredContent", "lifecycle", "terminal", "kind"]) as? String == "completed")
            #expect(awaited.value(for: ["result", "structuredContent", "output", "review"]) as? String == "review text")
            #expect(awaited.value(for: ["result", "structuredContent", "logs"]) == nil)
        }
    }

    @Test func streamableHTTPReportsFailedReviewStartAsToolError() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-1" })
        )

        try await withHTTPServer(store: store) { server in
            let endpoint = await server.url
            let key = UUID()
            let requestBody = try makeJSONBody([
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": [
                    "name": "review_start",
                    "arguments": [
                        "cwd": "/tmp/project",
                        "target": ["type": "uncommittedChanges"],
                    ],
                ],
            ])
            async let responseData = postJSONRPCData(
                endpoint: endpoint,
                key: key,
                bodyData: requestBody
            )
            await backend.yield(.failed("Backend failed"))
            let resolved = try decodeJSON(from: try await responseData)

            #expect(resolved.value(for: ["result", "isError"]) as? Bool == true)
            #expect(resolved.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-1")
            #expect(resolved.value(for: ["result", "structuredContent", "lifecycle", "status"]) as? String == "failed")
            #expect(resolved.value(for: ["result", "structuredContent", "lifecycle", "terminal", "kind"]) as? String == "failed")
            #expect(resolved.value(for: ["result", "structuredContent", "lifecycle", "terminal", "message"]) as? String == "Backend failed")
        }
    }

    @Test func streamableHTTPFiltersReviewListByClientAndCWD() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let included = CodexReviewJob.makeForTesting(
                id: "job-included",
                sessionID: CodexReviewMCP.ownerID(for: key),
                cwd: "/tmp/project",
                targetSummary: "Uncommitted changes",
                status: .succeeded,
                summary: "Done"
            )
            let otherSession = CodexReviewJob.makeForTesting(
                id: "job-other-session",
                sessionID: "other-session",
                cwd: "/tmp/project",
                targetSummary: "Uncommitted changes",
                status: .succeeded,
                summary: "Done"
            )
            let otherWorkspace = CodexReviewJob.makeForTesting(
                id: "job-other-workspace",
                sessionID: CodexReviewMCP.ownerID(for: key),
                cwd: "/tmp/other",
                targetSummary: "Uncommitted changes",
                status: .succeeded,
                summary: "Done"
            )
            store.loadForTesting(
                serverState: .running,
                workspaces: [
                    .init(cwd: "/tmp/project"),
                    .init(cwd: "/tmp/other"),
                ],
                jobs: [included, otherSession, otherWorkspace]
            )
            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_list",
                        "arguments": [
                            "sessionID": "other-session",
                            "cwd": "/tmp/project",
                            "statuses": ["succeeded"],
                        ],
                    ],
                ]
            )

            let items = try #require(response.value(for: ["result", "structuredContent", "items"]) as? [[String: Any]])
            #expect(items.compactMap { $0["jobId"] as? String } == ["job-included"])
        }
    }

    @Test func streamableHTTPEncodesEveryLifecycleTerminalShape() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            @MainActor func job(id: String, terminal: ReviewTerminalRecord? = nil) -> CodexReviewJob {
                let job = CodexReviewJob.makeForTesting(
                    id: id,
                    sessionID: CodexReviewMCP.ownerID(for: key),
                    cwd: "/tmp/project",
                    targetSummary: id,
                    status: .running,
                    summary: id
                )
                if let terminal {
                    job.finish(terminal, at: Date())
                }
                return job
            }

            let requested = ReviewCancellation.mcpClient(message: "Stop")
            let jobs = [
                job(id: "running"),
                job(id: "completed", terminal: .completed),
                job(id: "failed-null", terminal: .failed(message: nil)),
                job(id: "failed-message", terminal: .failed(message: "Failure")),
                job(id: "server", terminal: .interrupted(.server(message: nil))),
                job(id: "transport", terminal: .interrupted(.transport(message: "Disconnected"))),
                job(id: "previous", terminal: .interrupted(.previousProcessExit)),
                job(id: "requested", terminal: .interrupted(.requested(requested))),
            ]
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: jobs
            )

            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_list",
                        "arguments": ["limit": 20],
                    ],
                ]
            )
            let items = try #require(
                response.value(for: ["result", "structuredContent", "items"])
                    as? [[String: Any]]
            )
            let itemsByID = Dictionary(uniqueKeysWithValues: items.compactMap { item in
                (item["jobId"] as? String).map { ($0, item) }
            })
            func terminal(_ id: String) throws -> [String: Any]? {
                let item = try #require(itemsByID[id])
                let lifecycle = try #require(item["lifecycle"] as? [String: Any])
                if lifecycle["terminal"] is NSNull {
                    return nil
                }
                return try #require(lifecycle["terminal"] as? [String: Any])
            }

            #expect(try terminal("running") == nil)
            #expect(try terminal("completed")?["kind"] as? String == "completed")
            #expect(try terminal("failed-null")?["kind"] as? String == "failed")
            #expect(try terminal("failed-null")?["message"] is NSNull)
            #expect(try terminal("failed-message")?["message"] as? String == "Failure")

            let serverCause = try #require(terminal("server")?["cause"] as? [String: Any])
            #expect(serverCause["kind"] as? String == "server")
            #expect(serverCause["source"] is NSNull)
            #expect(serverCause["message"] is NSNull)
            let transportCause = try #require(terminal("transport")?["cause"] as? [String: Any])
            #expect(transportCause["kind"] as? String == "transport")
            #expect(transportCause["message"] as? String == "Disconnected")
            let previousCause = try #require(terminal("previous")?["cause"] as? [String: Any])
            #expect(previousCause["kind"] as? String == "previousProcessExit")
            #expect(previousCause["message"] is NSNull)
            let requestedCause = try #require(terminal("requested")?["cause"] as? [String: Any])
            #expect(requestedCause["kind"] as? String == "requested")
            #expect(requestedCause["source"] as? String == "mcpClient")
            #expect(requestedCause["message"] as? String == "Stop")
        }
    }

    @Test func streamableHTTPScopesReviewReadToClientKey() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: [
                    CodexReviewJob.makeForTesting(
                        id: "job-in-session",
                        sessionID: CodexReviewMCP.ownerID(for: key),
                        cwd: "/tmp/project",
                        targetSummary: "Included",
                        status: .succeeded,
                        summary: "Done",
                        logEntries: [
                            .init(kind: .command, groupID: "cmd-1", text: "$ swift test"),
                            .init(kind: .commandOutput, groupID: "cmd-1", text: "Tests passed"),
                            .init(kind: .agentMessage, text: "No correctness issues found."),
                            .init(
                                kind: .diagnostic,
                                text: "Developer detail",
                                audience: .developer
                            ),
                        ]
                    ),
                    CodexReviewJob.makeForTesting(
                        id: "job-other-session",
                        sessionID: "other-session",
                        cwd: "/tmp/project",
                        targetSummary: "Other",
                        status: .succeeded,
                        summary: "Done"
                    ),
                ]
            )

            let allowed = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": ["jobId": "job-in-session"],
                    ],
                ]
            )
            let denied = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": ["jobId": "job-other-session"],
                    ],
                ]
            )
            let allLogs = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": [
                            "jobId": "job-in-session",
                            "logFilter": "all",
                        ],
                    ],
                ]
            )

            #expect(allowed.value(for: ["result", "isError"]) == nil)
            #expect(allowed.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-in-session")
            let defaultLogs = allowed.value(for: ["result", "structuredContent", "logs"]) as? [[String: Any]]
            #expect(defaultLogs?.compactMap { $0["kind"] as? String } == ["command", "agentMessage"])
            #expect(defaultLogs?.allSatisfy { $0["audience"] == nil } == true)
            #expect(allowed.value(for: ["result", "structuredContent", "logsPage", "total"]) as? Int == 2)
            #expect(allowed.value(for: ["result", "structuredContent", "logsPage", "offset"]) as? Int == 0)
            #expect(allowed.value(for: ["result", "structuredContent", "logsPage", "limit"]) as? Int == 100)
            #expect(allowed.value(for: ["result", "structuredContent", "logsPage", "returned"]) as? Int == 2)
            let unfilteredLogs = allLogs.value(for: ["result", "structuredContent", "logs"]) as? [[String: Any]]
            #expect(unfilteredLogs?.compactMap { $0["kind"] as? String } == [
                "command",
                "commandOutput",
                "agentMessage",
                "diagnostic",
            ])
            #expect(unfilteredLogs?.dropLast().allSatisfy { $0["audience"] == nil } == true)
            let developerLog = try #require(unfilteredLogs?.last)
            #expect(developerLog["audience"] as? String == "developer")
            #expect(Set(developerLog.keys) == [
                "audience",
                "groupId",
                "id",
                "kind",
                "replacesGroup",
                "text",
                "timestamp",
            ])
            let readText = (allowed.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String
            #expect(readText == "Done")
            #expect(readText?.contains("rawLogText") == false)
            #expect(denied.value(for: ["result", "isError"]) as? Bool == true)
            #expect((denied.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String == "Job job-other-session was not found.")
        }
    }

    @Test func streamableHTTPReviewReadReturnsPagedRunningSummary() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            clock: .init(now: { Date(timeIntervalSince1970: 10) })
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let longLatest = "latest " + String(repeating: "x", count: 400)
            let entries = (0..<119).map { index in
                ReviewLogEntry(kind: .progress, text: "line-\(index)")
            } + [
                ReviewLogEntry(kind: .progress, text: longLatest),
            ]
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: [
                    CodexReviewJob.makeForTesting(
                        id: "job-running",
                        sessionID: CodexReviewMCP.ownerID(for: key),
                        cwd: "/tmp/project",
                        targetSummary: "Running",
                        status: .running,
                        startedAt: Date(timeIntervalSince1970: 5),
                        summary: "Review started.",
                        logEntries: entries
                    ),
                ]
            )

            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": [
                            "jobId": "job-running",
                            "logLimit": 5,
                        ],
                    ],
                ]
            )

            let logs = try #require(response.value(for: ["result", "structuredContent", "logs"]) as? [[String: Any]])
            let readText = try #require((response.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String)
            #expect(logs.compactMap { $0["text"] as? String }.first == "line-115")
            #expect(logs.count == 5)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "total"]) as? Int == 120)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "offset"]) as? Int == 115)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "limit"]) as? Int == 5)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "returned"]) as? Int == 5)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "hasMoreBefore"]) as? Bool == true)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "hasMoreAfter"]) as? Bool == false)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "previousOffset"]) as? Int == 110)
            #expect(response.value(for: ["result", "structuredContent", "logsPage", "nextOffset"]) is NSNull)
            #expect(readText.hasPrefix("Review running for 5s. Returned logs 116-120 of 120. Latest: latest "))
            #expect(readText.count < longLatest.count)
            #expect(readText.contains("Review started.") == false)
        }
    }

    @Test func streamableHTTPReviewReadRejectsInvalidPagingArguments() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: [
                    CodexReviewJob.makeForTesting(
                        id: "job-running",
                        sessionID: CodexReviewMCP.ownerID(for: key),
                        cwd: "/tmp/project",
                        targetSummary: "Running",
                        status: .running,
                        summary: "Review started."
                    ),
                ]
            )

            let negativeOffset = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": [
                            "jobId": "job-running",
                            "logOffset": -1,
                        ],
                    ],
                ]
            )
            let tooLargeLimit = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "tools/call",
                    "params": [
                        "name": "review_read",
                        "arguments": [
                            "jobId": "job-running",
                            "logLimit": CodexReviewAPI.Log.PageRequest.maxLimit + 1,
                        ],
                    ],
                ]
            )

            #expect(negativeOffset.value(for: ["result", "isError"]) as? Bool == true)
            #expect((negativeOffset.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String == "logOffset must be greater than or equal to 0.")
            #expect(tooLargeLimit.value(for: ["result", "isError"]) as? Bool == true)
            #expect((tooLargeLimit.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String == "logLimit must be between 1 and 500.")
        }
    }

    @Test func streamableHTTPCancelsReviewByClientScopedSelector() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-running" })
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let review = Task { @MainActor in
                try await store.startReview(
                    sessionID: CodexReviewMCP.ownerID(for: key),
                    request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
                )
            }
            try #require(await StoreSnapshotProbe(store: store).waitUntilRunAttempt(
                "attempt-1",
                jobID: "job-running"
            ) != nil)
            let cancellation = Task {
                let response = try await postJSONRPC(endpoint: await server.url, key: key, body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": [
                            "cwd": "/tmp/project",
                            "statuses": ["running"],
                            "reason": "Stop from MCP",
                        ],
                    ],
                ])
                return try JSONSerialization.data(withJSONObject: response)
            }
            try await backend.waitForInterruptReview(timeout: .seconds(2))
            await backend.yield(.cancelled("Stop from MCP"))
            let response = try #require(
                JSONSerialization.jsonObject(with: try await cancellation.value) as? [String: Any]
            )
            let result = try await review.value

            #expect(response.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-running")
            #expect(response.value(for: ["result", "structuredContent", "cancelled"]) as? Bool == true)
            #expect(response.value(for: ["result", "structuredContent", "lifecycle", "terminal", "kind"]) as? String == "interrupted")
            #expect(response.value(for: ["result", "structuredContent", "lifecycle", "terminal", "cause", "kind"]) as? String == "requested")
            #expect(response.value(for: ["result", "structuredContent", "lifecycle", "terminal", "cause", "source"]) as? String == "mcpClient")
            #expect(response.value(for: ["result", "structuredContent", "lifecycle", "terminal", "cause", "message"]) as? String == "Stop from MCP")
            #expect(result.core.lifecycle.status == .cancelled)
            #expect(result.core.lifecycle.cancellation?.message == "Stop from MCP")
        }
    }

    @Test func plainJSONCancelReturnsWhileTheBackendIsStillInterrupting() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )
        let configuration = CodexReviewMCPHTTPServer.Configuration(port: 0, boundedReviewWaitDuration: .milliseconds(50))
        try await withHTTPServer(store: store, configuration: configuration) { server in
            let key = UUID()
            let owner = CodexReviewMCP.ownerID(for: key)
            let job = try await store.startReview(
                sessionID: owner,
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
                waitTimeout: .zero
            )
            await backend.waitForStartReview()
            let request = try makeJSONBody([
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "review_cancel", "arguments": ["jobId": job.jobID]],
            ])
            let response: [String: Any]
            do {
                response = try decodeJSON(from: await postJSONRPCData(
                    endpoint: server.url, key: key, bodyData: request, timeoutInterval: 2
                ))
                try await backend.waitForInterruptReview(timeout: .seconds(2))
            } catch {
                await backend.yield(.cancelled("Stop"))
                throw error
            }
            await backend.yield(.cancelled("Stop"))
            let result = try #require(response.value(for: ["result", "structuredContent"]) as? [String: Any])
            #expect(result["jobId"] as? String == job.jobID)
            #expect(result["cancelled"] as? Bool == false)
            #expect(result.value(for: ["lifecycle", "terminal"]) is NSNull)
            #expect(result.value(for: ["lifecycle", "cancellation", "source"]) as? String == "mcpClient")
            #expect(result.value(for: ["nextAction", "tool"]) as? String == "review_await")
            let terminal = try await store.awaitReview(sessionID: owner, jobID: job.jobID, timeout: .seconds(2))
            #expect(terminal.core.lifecycle.status == .cancelled)
        }
    }

    @Test func streamableHTTPCancelDefaultsToActiveJobsForClient() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-running" })
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let review = Task { @MainActor in
                try await store.startReview(
                    sessionID: CodexReviewMCP.ownerID(for: key),
                    request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
                )
            }
            try #require(await StoreSnapshotProbe(store: store).waitUntilRunAttempt(
                "attempt-1",
                jobID: "job-running"
            ) != nil)
            let cancellation = Task {
                let response = try await postJSONRPC(endpoint: await server.url, key: key, body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": [
                            "cwd": "/tmp/project",
                            "reason": "Stop from MCP",
                        ],
                    ],
                ])
                return try JSONSerialization.data(withJSONObject: response)
            }
            try await backend.waitForInterruptReview(timeout: .seconds(2))
            await backend.yield(.cancelled("Stop from MCP"))
            let response = try #require(
                JSONSerialization.jsonObject(with: try await cancellation.value) as? [String: Any]
            )
            let result = try await review.value

            #expect(response.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-running")
            #expect(response.value(for: ["result", "structuredContent", "cancelled"]) as? Bool == true)
            #expect(result.core.lifecycle.status == .cancelled)
        }
    }

    @Test func streamableHTTPReportsAmbiguousCancelSelectorCandidates() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: [
                    CodexReviewJob.makeForTesting(
                        id: "job-running-1",
                        sessionID: CodexReviewMCP.ownerID(for: key),
                        cwd: "/tmp/project",
                        targetSummary: "First",
                        threadID: "thread-1",
                        turnID: "turn-1",
                        status: .running,
                        summary: "Running"
                    ),
                    CodexReviewJob.makeForTesting(
                        id: "job-running-2",
                        sessionID: CodexReviewMCP.ownerID(for: key),
                        cwd: "/tmp/project",
                        targetSummary: "Second",
                        threadID: "thread-2",
                        turnID: "turn-2",
                        status: .running,
                        summary: "Running"
                    ),
                ]
            )

            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": [
                            "cwd": "/tmp/project",
                            "reason": "Stop from MCP",
                        ],
                    ],
                ]
            )
            let text = (response.value(for: ["result", "content"]) as? [[String: Any]])?.first?["text"] as? String

            #expect(response.value(for: ["result", "isError"]) as? Bool == true)
            #expect(text?.contains("matched multiple jobs") == true)
            #expect(text?.contains("job-running-1") == true)
            #expect(text?.contains("job-running-2") == true)
        }
    }

    @Test func streamableHTTPCancelsDocumentedJobId() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend),
            idGenerator: .init(next: { "job-running" })
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let review = Task { @MainActor in
                try await store.startReview(
                    sessionID: CodexReviewMCP.ownerID(for: key),
                    request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
                )
            }
            try #require(await StoreSnapshotProbe(store: store).waitUntilRunAttempt(
                "attempt-1",
                jobID: "job-running"
            ) != nil)
            let invalid = try await postJSONRPC(endpoint: await server.url, key: key, body: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "review_cancel", "arguments": ["jobID": "unknown"]],
            ])
            #expect(invalid.value(for: ["result", "isError"]) as? Bool == true)
            #expect(store.job(id: "job-running")?.cancellationRequested == false)
            let cancellation = Task {
                let response = try await postJSONRPC(endpoint: await server.url, key: key, body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": [
                            "jobId": "job-running",
                            "reason": "Stop from MCP",
                        ],
                    ],
                ])
                return try JSONSerialization.data(withJSONObject: response)
            }
            try await backend.waitForInterruptReview(timeout: .seconds(2))
            await backend.yield(.cancelled("Stop from MCP"))
            let response = try #require(
                JSONSerialization.jsonObject(with: try await cancellation.value) as? [String: Any]
            )
            let result = try await review.value

            #expect(response.value(for: ["result", "structuredContent", "jobId"]) as? String == "job-running")
            #expect(result.core.lifecycle.status == .cancelled)
        }
    }

    @Test func streamableHTTPCannotCancelAnotherClientsJob() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let other = CodexReviewJob.makeForTesting(
                id: "job-other-session",
                sessionID: "other-session",
                cwd: "/tmp/project",
                targetSummary: "Other",
                threadID: "thread-other",
                turnID: "turn-other",
                status: .running,
                summary: "Running"
            )
            store.loadForTesting(
                serverState: .running,
                workspaces: [.init(cwd: "/tmp/project")],
                jobs: [other]
            )

            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": [
                        "name": "review_cancel",
                        "arguments": [
                            "jobId": "job-other-session",
                            "reason": "Stop from MCP",
                        ],
                    ],
                ]
            )

            #expect(response.value(for: ["result", "isError"]) as? Bool == true)
            #expect(other.core.lifecycle.status == .running)
        }
    }

    @Test func streamableHTTPListsAndReadsDiscoveryResources() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let listed = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "resources/list",
                ]
            )
            let resources = try #require(listed.value(for: ["result", "resources"]) as? [[String: Any]])
            #expect(resources.compactMap { $0["uri"] as? String }.contains("codex-review://help/targets/custom"))

            let read = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 3,
                    "method": "resources/read",
                    "params": [
                        "uri": "codex-review://help/targets/custom",
                    ],
                ]
            )
            let contents = try #require(read.value(for: ["result", "contents"]) as? [[String: Any]])
            #expect((contents.first?["text"] as? String)?.contains("instructions") == true)
        }
    }

    @Test func streamableHTTPListsResourceTemplates() async throws {
        let backend = FakeCodexReviewBackend()
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: backend)
        )

        try await withHTTPServer(store: store) { server in
            let key = UUID()
            let response = try await postJSONRPC(
                endpoint: await server.url,
                key: key,
                body: [
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "resources/templates/list",
                ]
            )
            let templates = try #require(response.value(for: ["result", "resourceTemplates"]) as? [[String: Any]])
            #expect(templates.compactMap { $0["uriTemplate"] as? String } == [
                "codex-review://help/tools/{tool}",
                "codex-review://help/targets/{target}",
            ])
        }
    }

    private func lifecycleError(
        operation: () async throws -> Void
    ) async -> CodexReviewMCPHTTPServer.LifecycleError? {
        do {
            try await operation()
            return nil
        } catch let error as CodexReviewMCPHTTPServer.LifecycleError {
            return error
        } catch {
            Issue.record("Unexpected lifecycle error: \(error)")
            return nil
        }
    }

    private func makeHTTPServer(
        configuration: CodexReviewMCPHTTPServer.Configuration = .init(
            host: "127.0.0.1",
            port: 0
        )
    ) -> CodexReviewMCPHTTPServer {
        let store = CodexReviewStore.makeTestingStore(
            backend: TestingCodexReviewStoreBackend(reviewBackend: FakeCodexReviewBackend())
        )
        return CodexReviewMCPHTTPServer(
            adapter: CodexReviewMCPServer(store: store),
            configuration: configuration
        )
    }

    private func withHTTPServer<T>(
        store: CodexReviewStore,
        configuration: CodexReviewMCPHTTPServer.Configuration = .init(
            host: "127.0.0.1",
            port: 0
        ),
        operation: (CodexReviewMCPHTTPServer) async throws -> T
    ) async throws -> T {
        let adapter = CodexReviewMCPServer(store: store)
        let server = CodexReviewMCPHTTPServer(
            adapter: adapter,
            configuration: configuration
        )

        try await server.start()
        do {
            let result = try await operation(server)
            try await server.stop()
            return result
        } catch {
            try? await server.stop()
            throw error
        }
    }

    private func postJSONRPC(
        endpoint: URL,
        key: UUID?,
        body: [String: Any]
    ) async throws -> [String: Any] {
        let data = try await postJSONRPCData(endpoint: endpoint, key: key, bodyData: makeJSONBody(body))
        return try decodeJSON(from: data)
    }

    private func makeJSONBody(_ body: [String: Any], progressToken: String? = nil) throws -> Data {
        var request = body
        var params = request["params"] as? [String: Any] ?? [:]
        var meta: [String: Any] = [
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": [:] as [String: Any],
        ]
        meta["progressToken"] = progressToken
        params["_meta"] = meta
        request["params"] = params
        return try JSONSerialization.data(withJSONObject: request)
    }

    private func makeSubscriptionBody() throws -> Data {
        try makeJSONBody([
            "jsonrpc": "2.0", "id": 1, "method": "subscriptions/listen",
            "params": ["notifications": ["toolsListChanged": true]],
        ])
    }

    private nonisolated func mcpHeaders(for body: Data?, key: UUID?) -> [String: String] {
        let object = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let params = object?["params"] as? [String: Any]
        var headers = [
            "MCP-Protocol-Version": "2026-07-28",
            "Mcp-Method": object?["method"] as? String ?? "tools/list",
        ]
        headers["Mcp-Name"] = (params?["name"] ?? params?["uri"]) as? String
        if let key {
            headers["Authorization"] = "Bearer \(key.uuidString)"
        }
        return headers
    }

    private func makeToolsListBody(id: Int) throws -> Data {
        try makeJSONBody([
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/list",
        ])
    }

    private func makeReviewStartBody(id: Int) throws -> Data {
        try makeJSONBody([
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": [
                "name": "review_start",
                "arguments": [
                    "cwd": "/tmp/project",
                    "target": ["type": "uncommittedChanges"],
                ],
            ],
        ])
    }

    private func rawHTTPRequest(
        endpoint: URL,
        version: String = "HTTP/1.1",
        key: UUID?,
        headers: [(String, String)] = [],
        body: Data? = nil
    ) throws -> Data {
        let components = try #require(URLComponents(url: endpoint, resolvingAgainstBaseURL: false))
        let host = try #require(components.host)
        let port = try #require(components.port)
        var requestHeaders: [(String, String)] = [
            ("Host", "\(host):\(port)"),
            ("Content-Type", "application/json"),
            ("Accept", "text/event-stream, application/json"),
        ]
        for (name, value) in mcpHeaders(for: body, key: key) where !headers.contains(where: { $0.0 == name }) {
            requestHeaders.append((name, value))
        }
        requestHeaders.append(contentsOf: headers)
        let hasFramingHeader = requestHeaders.contains { name, _ in
            name.caseInsensitiveCompare("Content-Length") == .orderedSame
                || name.caseInsensitiveCompare("Transfer-Encoding") == .orderedSame
        }
        if let body, hasFramingHeader == false {
            requestHeaders.append(("Content-Length", "\(body.count)"))
        }

        let serializedHeaders = requestHeaders
            .map { "\($0.0): \($0.1)\r\n" }
            .joined()
        var request = Data(
            "POST \(endpoint.path) \(version)\r\n\(serializedHeaders)\r\n".utf8
        )
        if let body {
            request.append(body)
        }
        return request
    }

    private func canonicalJSON(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated func postJSONRPCData(
        endpoint: URL,
        key: UUID?,
        bodyData: Data,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        expectedStatusCode: Int = 200
    ) async throws -> Data {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        for (name, value) in mcpHeaders(for: bodyData, key: key) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.httpBody = bodyData
        let (data, response) = try await URLSession.shared.data(for: request)
        let httpResponse = try #require(response as? HTTPURLResponse)
        #expect(httpResponse.statusCode == expectedStatusCode)
        #expect(httpResponse.value(forHTTPHeaderField: "MCP-Session-Id") == nil)
        return data
    }

    private func decodeEvents(from data: Data) throws -> [[String: Any]] {
        try String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("data: ") }.map {
            try decodeJSON(from: Data($0.dropFirst("data: ".count).utf8))
        }
    }

    private func decodeJSON(from data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func waitUntil(
        timeout: Duration,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while await condition() == false {
            if clock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

private final class RawHTTPConnection: @unchecked Sendable {
    private let descriptor: Int32
    private let lock = NSLock()
    private var bufferedInput = Data()
    private var isClosed = false

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func connect(to endpoint: URL) async throws -> RawHTTPConnection {
        let components = try #require(URLComponents(url: endpoint, resolvingAgainstBaseURL: false))
        let host = try #require(components.host)
        let ipv4Host = host == "localhost" ? "127.0.0.1" : host
        let port = try #require(components.port)
        return try await Task.detached {
            let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else {
                throw currentPOSIXError()
            }
            do {
                var noSignal = Int32(1)
                _ = withUnsafePointer(to: &noSignal) {
                    Darwin.setsockopt(
                        descriptor,
                        SOL_SOCKET,
                        SO_NOSIGPIPE,
                        $0,
                        socklen_t(MemoryLayout<Int32>.size)
                    )
                }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                _ = withUnsafePointer(to: &timeout) {
                    Darwin.setsockopt(
                        descriptor,
                        SOL_SOCKET,
                        SO_RCVTIMEO,
                        $0,
                        socklen_t(MemoryLayout<timeval>.size)
                    )
                }

                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(port).bigEndian
                guard inet_pton(AF_INET, ipv4Host, &address.sin_addr) == 1 else {
                    throw testError("Unable to resolve IPv4 loopback host \(host)")
                }
                let connected = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(
                            descriptor,
                            $0,
                            socklen_t(MemoryLayout<sockaddr_in>.size)
                        )
                    }
                }
                guard connected == 0 else {
                    throw currentPOSIXError()
                }
                return RawHTTPConnection(descriptor: descriptor)
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        }.value
    }

    func send(_ bytes: Data) async throws {
        let descriptor = self.descriptor
        try await Task.detached {
            try bytes.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else {
                    return
                }
                var sent = 0
                while sent < rawBuffer.count {
                    let count = Darwin.send(
                        descriptor,
                        baseAddress.advanced(by: sent),
                        rawBuffer.count - sent,
                        0
                    )
                    if count < 0, errno == EINTR {
                        continue
                    }
                    guard count > 0 else {
                        throw currentPOSIXError()
                    }
                    sent += count
                }
            }
        }.value
    }

    func readResponseHead() async throws -> String {
        String(decoding: try await readUntil(Data("\r\n\r\n".utf8)), as: UTF8.self)
    }

    func readUntil(_ terminator: Data) async throws -> Data {
        let descriptor = self.descriptor
        var bytes = lock.withLock {
            defer { bufferedInput.removeAll(keepingCapacity: false) }
            return bufferedInput
        }
        let result = try await Task.detached {
            while let range = bytes.range(of: terminator) {
                let head = Data(bytes[..<range.upperBound])
                let remainder = Data(bytes[range.upperBound...])
                return (head, remainder)
            }
            while true {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
                if count < 0, errno == EINTR {
                    continue
                }
                guard count > 0 else {
                    if count == 0 {
                        throw testError("Connection closed before the response head completed")
                    }
                    throw currentPOSIXError()
                }
                bytes.append(contentsOf: buffer.prefix(count))
                if let range = bytes.range(of: terminator) {
                    let head = Data(bytes[..<range.upperBound])
                    let remainder = Data(bytes[range.upperBound...])
                    return (head, remainder)
                }
            }
        }.value
        lock.withLock {
            bufferedInput = result.1 + bufferedInput
        }
        return result.0
    }

    func readUntilEOF() async throws -> Data {
        let descriptor = self.descriptor
        var bytes = lock.withLock {
            defer { bufferedInput.removeAll(keepingCapacity: false) }
            return bufferedInput
        }
        return try await Task.detached {
            while true {
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
                if count < 0, errno == EINTR {
                    continue
                }
                if count == 0 {
                    return bytes
                }
                guard count > 0 else {
                    throw currentPOSIXError()
                }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }.value
    }

    func close() {
        let shouldClose = lock.withLock {
            guard isClosed == false else {
                return false
            }
            isClosed = true
            return true
        }
        if shouldClose {
            Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
    }

    func finishSending() throws {
        guard Darwin.shutdown(descriptor, SHUT_WR) == 0 else {
            throw currentPOSIXError()
        }
    }

    func reset() {
        let shouldClose = lock.withLock {
            guard isClosed == false else { return false }
            isClosed = true
            return true
        }
        if shouldClose {
            var option = linger(l_onoff: 1, l_linger: 0)
            _ = withUnsafePointer(to: &option) {
                Darwin.setsockopt(
                    descriptor,
                    SOL_SOCKET,
                    SO_LINGER,
                    $0,
                    socklen_t(MemoryLayout<linger>.size)
                )
            }
            Darwin.close(descriptor)
        }
    }

    deinit {
        close()
    }
}

private nonisolated func currentPOSIXError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
}

private nonisolated func testError(_ message: String) -> NSError {
    NSError(
        domain: "CodexReviewMCPHTTPServerTests",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: message]
    )
}

private extension [String: Any] {
    func value(for path: [String]) -> Any? {
        var current: Any? = self
        for component in path {
            current = (current as? [String: Any])?[component]
        }
        return current
    }
}
