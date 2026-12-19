import Foundation
import AppKit
import AuthenticationServices
import Testing
@_spi(ApplicationHostSupport) import CodexReview
import CodexReviewAppServer
import CodexReviewHost
import CodexReviewMCPServer
import CodexReviewTesting

private enum HostCloseFailure: LocalizedError, Equatable, Sendable {
    case injected

    var errorDescription: String? {
        "Injected host close failure."
    }
}

@Suite("host composition")
@MainActor
struct CodexReviewHostTests {
    @Test func failedPreparationMustCloseBeforeInstallingOrStartingAgain() async throws {
        let homeURL = try temporaryHome()
        let preparation = FakeJSONRPCTransport()
        let replacement = FakeJSONRPCTransport()
        try await preparation.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        await preparation.enqueueFailure(.responseError(code: -32602, message: "Cannot read account"), for: "account/read")
        try await enqueueRuntimeStartResponses(replacement)
        let delayedClose = DelayedCloseConfirmationTransport(base: preparation)
        let server = ControlledMCPHTTPServer(endpoint: try #require(URL(string: "http://127.0.0.1:19439/mcp")))
        var transports: [any JSONRPC.Transport] = [delayedClose, replacement]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in server },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start()
        guard case .failed(let message) = store.serverState else {
            Issue.record("Expected startup failure")
            return
        }
        #expect(message.contains("Cannot read account"))
        #expect(message.contains("Injected host close failure"))
        var installations = 0
        await #expect(throws: HostCloseFailure.injected) {
            try await store.updateCodex(when: .immediately) { installations += 1 }
        }
        #expect(!store.shouldRetryCodexRestart(updateAvailable: true))
        await store.restart()
        #expect(installations == 0)
        #expect(transports.count == 1)
        await delayedClose.finishProcessTermination()
        try await store.updateCodex(when: .immediately) { installations += 1 }
        #expect(installations == 1)
        #expect(store.serverState == .running)
        await store.stop()
    }

    @Test func updateRecoveryConfirmsPhysicalClosureWithoutReplayingCachedFailure() async throws {
        let homeURL = try temporaryHome()
        let original = FakeJSONRPCTransport()
        let replacement = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(original)
        try await enqueueRuntimeStartResponses(replacement)
        let delayedClose = DelayedCloseConfirmationTransport(base: original)
        let server = ControlledMCPHTTPServer(endpoint: try #require(URL(string: "http://127.0.0.1:19439/mcp")))
        var transports: [any JSONRPC.Transport] = [delayedClose, replacement]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in server },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start()
        store.suspendReviewStarts()
        let queued = try await store.startReview(sessionID: "owner", request: .init(cwd: "/tmp/project", target: .uncommittedChanges), waitTimeout: .zero)
        var installations = 0
        do {
            try await store.updateCodex(when: .immediately) { installations += 1 }
            Issue.record("Expected close failure")
        } catch { #expect(error.localizedDescription.contains("Injected host close failure")) }
        await store.restart()
        #expect(transports.count == 1)
        #expect(store.job(id: queued.jobID)?.core.lifecycle.status == .queued)
        #expect(server.stopCallCount == 0)
        _ = try await store.cancelReview(jobID: queued.jobID, sessionID: "owner")
        await delayedClose.finishProcessTermination()
        await store.restart()
        #expect(store.serverState == .running)
        #expect(transports.isEmpty)
        #expect(installations == 0)
        #expect(await delayedClose.closeCalls == 1)
        #expect(server.startCallCount == 1)
        await store.stop()
    }

    enum Replacement: CaseIterable { case manual, external, relinking, missingUntilRetry }

    @Test(arguments: Replacement.allCases)
    func liveRuntimeUpdatePreservesMCPAndDispatchesQueueOnNewTransport(replacement: Replacement) async throws {
        let homeURL = try temporaryHome()
        let old = FakeJSONRPCTransport()
        let new = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(old)
        try await enqueueRuntimeStartResponses(new)
        try await enqueueLiveRouteReviewStartResponses(new, threadID: "new-thread", turnID: "new-turn")
        try await new.enqueue(EmptyResponse(), for: "turn/interrupt")
        try await enqueueReviewCleanupResponses(new)
        let server = ControlledMCPHTTPServer(endpoint: try #require(URL(string: "http://127.0.0.1:19438/mcp")))
        let launcher = homeURL.appending(path: "codex")
        let executable = homeURL.appending(path: "codex-v1")
        let updated = homeURL.appending(path: "codex-v2")
        for url in [executable, updated] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: executable)
        var configuration = CodexExecutableResolver.Configuration.live()
        if replacement == .relinking {
            let fileSystem = configuration.fileSystem
            configuration.fileSystem.isExecutableRegularFile = { url in
                let exists = fileSystem.isExecutableRegularFile(url)
                if !exists {
                    do { try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: updated) }
                    catch { Issue.record(error) }
                }
                return exists
            }
        }
        var transports = [old, new]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(codexExecutablePath: launcher.path),
            codexExecutableResolver: .init(configuration: configuration),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in server },
            mcpHTTPServerBindChecker: { _ in },
            resolvedTransportFactory: { _, url in
                let expected = transports.count == 2 || replacement == .manual ? executable : updated
                #expect(url == expected.resolvingSymlinksInPath())
                return try #require(transports.isEmpty ? nil : transports.removeFirst())
            }
        )
        await store.start()
        if replacement != .manual {
            try FileManager.default.removeItem(at: launcher)
            if replacement == .external {
                try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: updated)
            }
            try FileManager.default.removeItem(at: executable)
        } else {
            store.suspendReviewStarts()
        }
        let queued = try await store.startReview(
            sessionID: "client", request: .init(cwd: "/tmp/project", target: .uncommittedChanges), waitTimeout: .zero
        )
        if replacement == .missingUntilRetry {
            try #require(await waitUntil(timeout: .seconds(5)) {
                if case .reloadFailed = store.codexUpdateState { return true }
                return false
            })
            #expect(store.job(id: queued.jobID)?.core.lifecycle.status == .queued)
            #expect(server.stopCallCount == 0)
            try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: updated)
            await store.start()
        } else if replacement == .manual {
            try await store.updateCodex(when: .immediately) {
                #expect(await old.isClosedForTesting())
                #expect(store.job(id: queued.jobID)?.core.lifecycle.status == .queued)
                #expect(server.stopCallCount == 0)
            }
        }
        try #require(await StoreSnapshotProbe(store: store).waitUntil { $0.job()?.activeRun?.turnID == "new-turn" } != nil)
        #expect(await old.recordedRequests().contains { $0.method == "thread/start" } == false)
        #expect(server.startCallCount == 1)
        #expect(store.serverURL == server.endpoint)
        let cancel = Task { try await store.cancelReview(jobID: queued.jobID, sessionID: "client") }
        try #require(await waitUntil(timeout: .seconds(2)) { await new.recordedRequests().contains { $0.method == "turn/interrupt" } })
        try await emitInterruptedTurn(new, threadID: "new-thread", turnID: "new-turn", message: "Cancelled.")
        _ = try await cancel.value
        await store.stop()
    }

    @Test func teardownIntentDerivesReasonStateAndDiagnosticsFromOneValue() {
        let explicit = ReviewRuntimeTeardownIntent.explicitStop
        #expect(explicit.reviewCancellation == .system(message: "Review runtime stopped."))
        #expect(explicit.finalState == .stopped)
        #expect(explicit.diagnosticContext == "runtime stop")
        #expect(explicit.cleanupTimeoutWarning == "Timed out cleaning active reviews before stopping runtime")

        let failure = ReviewRuntimeTeardownIntent.unexpectedFailure("Connection lost.")
        let message = "Review runtime stopped unexpectedly: Connection lost."
        #expect(failure.reviewCancellation == .system(message: message))
        #expect(failure.finalState == .failed(message))
        #expect(failure.diagnosticContext == "runtime failure")
        #expect(failure.cleanupTimeoutWarning == "Timed out cleaning active reviews after runtime failure")
    }

    @Test func liveHostLoadsReviewSettingsAndWritesModelDefinedEffort() async throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let transport = FakeJSONRPCTransport()
        let initial = AppServerAPI.Config.Snapshot(reviewModel: "review-model", modelReasoningEffort: "ultra")
        try await enqueueRuntimeStartResponses(transport, accountEmail: "review@example.com", config: initial)
        let server = ControlledMCPHTTPServer(endpoint: try #require(URL(string: "http://127.0.0.1:9417/mcp")))
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": home.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in server },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transport }
        )

        await store.start()
        try await enqueueLiveRouteReviewStartResponses(transport, threadID: "first-thread", turnID: "first-turn")
        try await enqueueReviewCleanupResponses(transport)
        let review = try await store.startReview(
            sessionID: "client", request: .init(cwd: home.path, target: .uncommittedChanges), waitTimeout: .zero
        )
        try #require(await StoreSnapshotProbe(store: store).waitUntil {
            $0.job()?.activeRun?.turnID == "first-turn"
        } != nil)
        let start = try #require(await transport.recordedRequests().first { $0.method == "thread/start" })
        let threadParams = try #require(JSONSerialization.jsonObject(with: start.params) as? [String: Any])
        #expect(threadParams["model"] as? String == "review-model")
        try await emitInterruptedTurn(transport, threadID: "first-thread", turnID: "first-turn", message: "Finished test")
        _ = try await store.awaitReview(sessionID: "client", jobID: review.jobID, timeout: .seconds(2))

        #expect(store.settings.selectedReasoningEffort == .ultra)
        #expect(store.auth.selectedAccount?.accountKey == "review@example.com")

        let effort = try #require(CodexReviewSettings.ReasoningEffort(rawValue: "future-effort"))
        let beforeWrite = await transport.recordedRequests().count
        await transport.enqueueRawResponse(Data(#"{"status":"ok"}"#.utf8), for: "config/batchWrite")
        await store.updateSettingsReasoningEffort(effort)
        let requests = await transport.recordedRequests().dropFirst(beforeWrite)
        #expect(requests.map(\.method).filter { $0.hasPrefix("config") || $0 == "model/list" } == ["config/batchWrite"])
        let write = try #require(requests.first { $0.method == "config/batchWrite" })
        let params = try #require(JSONSerialization.jsonObject(with: write.params) as? [String: Any])
        let edit = try #require((params["edits"] as? [[String: Any]])?.first)
        #expect(edit["keyPath"] as? String == "model_reasoning_effort")
        #expect(edit["value"] as? String == effort.rawValue)
        #expect(store.settings.selectedReasoningEffort == effort)
        #expect(store.backend.initialSettingsSnapshot.reasoningEffort == effort)
        #expect(store.settings.lastErrorMessage == nil)

        func enqueueSettingsRead(_ effort: String) async throws {
            var config = initial
            config.modelReasoningEffort = effort
            try await transport.enqueue(AppServerAPI.Config.Read.Response(config: config), for: "config/read")
            try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        }

        await transport.enqueueRawResponse(Data(#"{"status":"okOverridden"}"#.utf8), for: "config/batchWrite")
        try await enqueueSettingsRead("high")
        await store.updateSettingsReasoningEffort(.low)
        #expect(store.backend.initialSettingsSnapshot.reasoningEffort == .high)

        await transport.enqueueRawResponse(Data(#"{"status":"ok"}"#.utf8), for: "config/batchWrite")
        try await enqueueSettingsRead("medium")
        await transport.beforeReturningNextResponse(method: "config/read") {
            await store.updateSettingsServiceTier(.flex)
        }
        await transport.enqueueRawResponse(Data(#"{"status":"ok"}"#.utf8), for: "config/batchWrite")
        await store.clearSettingsReasoningEffort()
        #expect(store.backend.initialSettingsSnapshot.reasoningEffort == .medium)
        #expect(store.backend.initialSettingsSnapshot.serviceTier == .flex)
        #expect(store.settings.selectedServiceTier == .flex)
        #expect(store.settings.lastErrorMessage == nil)

        await transport.enqueueFailure(.responseError(code: -32602, message: "Invalid effort"), for: "config/batchWrite")
        await store.updateSettingsReasoningEffort(.high)
        #expect(store.settings.lastErrorMessage != nil)
        #expect(store.backend.initialSettingsSnapshot.reasoningEffort == .medium)

        try await enqueueSettingsRead("ultra")
        await store.refreshSettings()
        #expect(store.settings.selectedReasoningEffort == .ultra)
        await store.stop()
    }

    @Test func runtimePreferencesNormalizeInvalidValues() {
        let preferences = CodexReviewRuntime.Preferences(
            codexHomePath: "  ",
            mcpHost: "\n",
            mcpPort: 0,
            mcpPath: "custom-mcp",
            codexExecutablePath: "\t"
        )

        #expect(preferences.codexHomePath == nil)
        #expect(preferences.mcpHost == "localhost")
        #expect(preferences.mcpPort == 9417)
        #expect(preferences.mcpPath == "/custom-mcp")
        #expect(preferences.codexExecutablePath == nil)
    }

    @Test(arguments: [
        "::1",
        "[::1]",
        "localhost:9417",
        "http://localhost",
        "256.256.256.256",
        "-foo",
        "..",
    ])
    func runtimePreferencesDefaultInvalidMCPHosts(host: String) {
        let preferences = CodexReviewRuntime.Preferences(mcpHost: host)
        #expect(preferences.mcpHost == "localhost")
    }

    @Test(arguments: ["localhost", "127.0.0.1", "0.0.0.0", "example.com", "xn--bcher-kva.de"])
    func runtimePreferencesKeepValidMCPHosts(host: String) {
        let preferences = CodexReviewRuntime.Preferences(mcpHost: host)
        #expect(preferences.mcpHost == host)
    }

    @Test(arguments: ["custom mcp", "/custom?mcp", "/custom#mcp", "/custom%20mcp"])
    func runtimePreferencesDefaultEscapedMCPPaths(path: String) {
        let preferences = CodexReviewRuntime.Preferences(mcpPath: path)
        #expect(preferences.mcpPath == "/mcp")
    }

    @Test func runtimePreferencesDefaultRelativePaths() {
        let preferences = CodexReviewRuntime.Preferences(
            codexHomePath: "tmp/home",
            codexExecutablePath: "codex"
        )

        #expect(preferences.codexHomePath == nil)
        #expect(preferences.codexExecutablePath == nil)
    }

    @Test func runtimePreferencesExpandHomeRelativePaths() {
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let preferences = CodexReviewRuntime.Preferences(
            codexHomePath: " ~/.codex_review ",
            codexExecutablePath: " ~/bin/codex "
        )

        #expect(preferences.codexHomePath == "\(homePath)/.codex_review")
        #expect(preferences.codexExecutablePath == "\(homePath)/bin/codex")

        let homeOnlyPreferences = CodexReviewRuntime.Preferences(codexHomePath: "~")
        #expect(homeOnlyPreferences.codexHomePath == homePath)
    }

    @Test func userDefaultsRuntimePreferencesStoreRoundTripsNormalizedPreferences() throws {
        let store = CodexReviewRuntime.UserDefaultsPreferencesStore(
            storage: InMemoryCodexReviewDefaultsStorage(),
            key: "codexReview.runtimePreferences"
        )

        try store.save(.init(
            codexHomePath: " /tmp/codex-review-home ",
            mcpHost: " ",
            mcpPort: -1,
            mcpPath: "custom-mcp",
            codexExecutablePath: " /tmp/codex "
        ))

        #expect(store.load() == .init(
            codexHomePath: "/tmp/codex-review-home",
            mcpHost: "localhost",
            mcpPort: 9417,
            mcpPath: "/custom-mcp",
            codexExecutablePath: "/tmp/codex"
        ))
    }

    @Test func liveStoreUsesRuntimePreferenceCodexHome() async throws {
        let homeURL = try temporaryHome()
        let configuredCodexHomeURL = homeURL.appendingPathComponent("custom-codex-home", isDirectory: true)
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(codexHomePath: configuredCodexHomeURL.path),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == configuredCodexHomeURL)
                return transport
            }
        )

        await store.start(forceRestartIfNeeded: true)

        #expect(store.serverState == .running)
        await store.stop()
    }

    @Test func liveStorePassesRuntimePreferenceMCPPortAndPathToHTTPServerFactory() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        var capturedConfiguration: CodexReviewMCPHTTPServer.Configuration?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(
                mcpPort: 54321,
                mcpPath: "custom-mcp"
            ),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { store, configuration in
                capturedConfiguration = configuration
                return CodexReviewMCPHTTPServer(
                    adapter: CodexReviewMCPServer(store: store),
                    configuration: .init(
                        host: configuration.host,
                        port: 0,
                        endpoint: configuration.endpoint
                    )
                )
            },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transport }
        )

        await store.start(forceRestartIfNeeded: true)
        let serverURL = try #require(store.serverURL)

        #expect(capturedConfiguration?.port == 54321)
        #expect(capturedConfiguration?.endpoint == "/custom-mcp")
        #expect(serverURL.path == "/custom-mcp")
        await store.stop()
    }

    @Test func liveStoreKeepsThrowingMCPStopAtItsNonthrowingBoundary() async throws {
        let homeURL = try temporaryHome()
        let firstTransport = FakeJSONRPCTransport()
        let secondTransport = FakeJSONRPCTransport()
        for transport in [firstTransport, secondTransport] {
            try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
            try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
            try await transport.enqueue(
                AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
                for: "config/read"
            )
            try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        }
        let firstServer = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19432/mcp")),
            stopFailure: .injected
        )
        let secondServer = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19433/mcp"))
        )
        var servers = [firstServer, secondServer]
        var transports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in servers.removeFirst() },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transports.removeFirst() }
        )

        await store.start()
        #expect(store.serverURL == firstServer.endpoint)
        await store.stop()
        #expect(store.serverState == .stopped)
        #expect(firstServer.startCallCount == 1)
        #expect(firstServer.stopCallCount == 1)

        await store.start()
        #expect(store.serverURL == secondServer.endpoint)
        #expect(secondServer.startCallCount == 1)
        await store.stop()
        #expect(secondServer.stopCallCount == 1)
        #expect(servers.isEmpty)
        #expect(transports.isEmpty)
    }

    @Test func liveStoreStopsMCPServerAfterItsStartFails() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let server = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19434/mcp")),
            startFailure: .injected
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in server },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transport }
        )

        await store.start()

        guard case .failed(let message) = store.serverState else {
            Issue.record("Expected failed server state.")
            return
        }
        #expect(message == HostCloseFailure.injected.localizedDescription)
        #expect(store.serverURL == nil)
        #expect(server.startCallCount == 1)
        #expect(server.stopCallCount == 1)
    }

    @Test func liveSameAccountRestartRetainsMCPListenerAndURL() async throws {
        let homeURL = try temporaryHome()
        let firstTransport = FakeJSONRPCTransport()
        let secondTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(firstTransport)
        try await enqueueRuntimeStartResponses(secondTransport)
        let server = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19435/mcp"))
        )
        var transports = [firstTransport, secondTransport]
        var serverFactoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in
                serverFactoryCallCount += 1
                return server
            },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transports.removeFirst() }
        )

        await store.start()
        let firstURL = store.serverURL
        await store.restart()

        #expect(store.serverState == .running)
        #expect(store.serverURL == firstURL)
        #expect(serverFactoryCallCount == 1)
        #expect(server.startCallCount == 1)
        #expect(server.stopCallCount == 0)
        #expect(await firstTransport.isClosedForTesting())
        #expect(transports.isEmpty)

        await store.stop()
        #expect(server.stopCallCount == 1)
    }

    @Test func liveExplicitOutcomeUnknownStartRetainsProvisionalRouteForExactCleanup() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Thread.Start.Response(threadID: "route-thread", model: "gpt-5"),
            for: "thread/start"
        )
        await transport.enqueueCancellation(for: "turn/start")
        try await enqueueReviewCleanupResponses(transport)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start()
        let admission = ReviewStartAdmission()

        await #expect(throws: CancellationError.self) {
            try await store.backend.startReview(
                makeLiveRouteReviewStartRequest(jobID: "job-outcome-unknown"),
                admission: admission
            )
        }
        guard case .startingReview(let preparedRun, .outcomeUnknown) = await admission.currentPhase() else {
            Issue.record("Outcome-unknown review start did not retain its prepared run.")
            await store.stop()
            return
        }
        #expect(store.liveReviewAttemptRouteCountForTesting == 1)
        let methodsBeforeCleanup = await transport.recordedRequests().map(\.method)
        #expect(methodsBeforeCleanup.contains("thread/backgroundTerminals/clean") == false)
        #expect(methodsBeforeCleanup.contains("thread/unsubscribe") == false)
        #expect(methodsBeforeCleanup.contains("thread/delete") == false)

        var lateActiveRun = preparedRun
        lateActiveRun.turnID = "late-turn"
        lateActiveRun.reviewThreadID = "late-review-thread"
        try await store.backend.cleanupReview(lateActiveRun)

        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        let methodsAfterCleanup = await transport.recordedRequests().map(\.method)
        #expect(methodsAfterCleanup.filter { $0 == "thread/backgroundTerminals/clean" }.count == 1)
        #expect(methodsAfterCleanup.filter { $0 == "thread/unsubscribe" }.count == 1)
        #expect(methodsAfterCleanup.filter { $0 == "thread/delete" }.count == 1)
        let deletedThreadIDs = try await transport.recordedRequests()
            .filter { $0.method == "thread/delete" }
            .map {
                try JSONDecoder().decode(
                    AppServerAPI.Thread.Delete.Params.self,
                    from: $0.params
                ).threadID
            }
        #expect(deletedThreadIDs == ["route-thread"])
        await #expect(throws: ReviewRuntimeCloseFailure.self) {
            try await store.backend.cleanupReview(lateActiveRun)
        }
        #expect(await transport.recordedRequests().map(\.method) == methodsAfterCleanup)
        await store.stop()
    }

    @Test func notificationFirstCleanupInvalidationClaimsOneEventualReplacement() async throws {
        let transport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "route-thread",
            turnID: "turn-1"
        )
        let cleanupGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "thread/backgroundTerminals/clean",
            gate: cleanupGate
        )
        try await enqueueRuntimeStartResponses(replacementTransport)
        try await enqueueLiveRouteReviewStartResponses(
            replacementTransport,
            threadID: "replacement-thread",
            turnID: "replacement-turn"
        )
        try await enqueueReviewCleanupResponses(replacementTransport)
        let replacementFactoryStarted = AsyncGate()
        let replacementFactoryGate = AsyncGate()
        var transports = [transport, replacementTransport]
        var factoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in
                factoryCallCount += 1
                if factoryCallCount == 2 {
                    await replacementFactoryStarted.open()
                    await replacementFactoryGate.waitIgnoringCancellation()
                }
                return transports.removeFirst()
            }
        )
        await store.start()
        await transport.waitForNotificationStreamCount(1)
        let attempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-cleanup-invalidation"),
            admission: ReviewStartAdmission()
        )
        let cleanup = Task { @MainActor in
            try await store.backend.cleanupReview(attempt.run)
        }
        await transport.waitForActiveRequests(method: "thread/backgroundTerminals/clean")

        await transport.finishNotificationStreams(
            throwing: JSONRPC.Error.transportTerminated(.ownerClose)
        )
        await transport.waitUntilClosedForTesting()
        await #expect(throws: ReviewRuntimeCloseFailure.self) {
            try await cleanup.value
        }
        await replacementFactoryStarted.wait()
        guard case .acquiring(_, _, let replacementTask) = store.runtimeState else {
            Issue.record("Expected cleanup recovery to own an eventual replacement task.")
            return
        }

        #expect(await transport.isClosedForTesting())
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(factoryCallCount == 2)
        #expect(store.serverState != .running)

        await replacementFactoryGate.open()
        await replacementTask.value
        #expect(store.serverState == .running)
        let replacementAttempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-replacement"),
            admission: ReviewStartAdmission()
        )
        try await store.backend.cleanupReview(replacementAttempt.run)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        await store.stop()
    }

    @Test func cleanupFirstTransportInvalidationClaimsOneEventualReplacement() async throws {
        let transport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "route-thread",
            turnID: "turn-1"
        )
        await transport.enqueueTransportFailure(
            message: "raw cleanup I/O failed",
            for: "thread/backgroundTerminals/clean"
        )
        try await enqueueRuntimeStartResponses(replacementTransport)
        try await enqueueLiveRouteReviewStartResponses(
            replacementTransport,
            threadID: "replacement-thread",
            turnID: "replacement-turn"
        )
        try await enqueueReviewCleanupResponses(replacementTransport)
        var transports = [transport, replacementTransport]
        var factoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in
                factoryCallCount += 1
                return transports.removeFirst()
            }
        )
        await store.start()
        let attempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-cleanup-first"),
            admission: ReviewStartAdmission()
        )

        await #expect(throws: ReviewRuntimeCloseFailure.connection(
            "thread/backgroundTerminals/clean for route-thread: "
                + "App-server cleanup request failed during transport: raw cleanup I/O failed"
        )) {
            try await store.backend.cleanupReview(attempt.run)
        }
        await waitForRuntimeLifecycleSettlement(store)

        #expect(await transport.isClosedForTesting())
        #expect(factoryCallCount == 2)
        #expect(store.serverState == .running)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)

        let replacement = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-after-cleanup-first"),
            admission: ReviewStartAdmission()
        )
        try await store.backend.cleanupReview(replacement.run)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        await store.stop()
    }

    @Test func liveCancelledCleanupKeepsRuntimeAndOtherReviewRoute() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        for id in ["finished", "active"] {
            try await enqueueLiveRouteReviewStartResponses(transport, threadID: id, turnID: "\(id)-turn")
        }
        await transport.holdNext(method: "thread/backgroundTerminals/clean", gate: AsyncGate())
        try await enqueueReviewCleanupResponses(transport)
        var factoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in
                factoryCallCount += 1
                return transport
            }
        )
        await store.start()
        let finished = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "finished"), admission: ReviewStartAdmission()
        )
        let active = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "active"), admission: ReviewStartAdmission()
        )
        let cleanup = Task { try await store.backend.cleanupReview(finished.run) }
        await transport.waitForActiveRequests(method: "thread/backgroundTerminals/clean")
        cleanup.cancel()
        await #expect(throws: CancellationError.self) { try await cleanup.value }

        #expect(await transport.isClosedForTesting() == false)
        #expect(factoryCallCount == 1)
        #expect(store.serverState == .running)
        #expect(store.liveReviewAttemptRouteCountForTesting == 1)
        try await store.backend.cleanupReview(active.run)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(factoryCallCount == 1)
        await store.stop()
    }

    @Test func reviewWorkerCleanupReturnsBeforeItsRuntimeReplacementCompletes() async throws {
        let transport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "route-thread",
            turnID: "turn-1"
        )
        try await transport.enqueue(EmptyResponse(), for: "turn/interrupt")
        let interruptAccepted = AsyncGate()
        await transport.beforeReturningNextResponse(method: "turn/interrupt") {
            await interruptAccepted.open()
        }
        let cleanupStarted = AsyncGate()
        await transport.beforeReturningNextResponse(
            method: "thread/backgroundTerminals/clean"
        ) {
            await cleanupStarted.open()
        }
        await transport.enqueueTransportFailure(
            message: "cleanup transport failed",
            for: "thread/backgroundTerminals/clean"
        )
        try await enqueueRuntimeStartResponses(replacementTransport)
        let replacementFactoryStarted = AsyncGate()
        let replacementFactoryGate = AsyncGate()
        var transports = [transport, replacementTransport]
        var factoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .seconds(30),
            transportFactory: { _ in
                factoryCallCount += 1
                if factoryCallCount == 2 {
                    await replacementFactoryStarted.open()
                    await replacementFactoryGate.waitIgnoringCancellation()
                }
                return transports.removeFirst()
            }
        )
        await store.start()
        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-worker-cleanup",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        let active = try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-1"
        })
        let jobID = try #require(active.jobs.first?.jobID)
        let cancel = Task { @MainActor in
            try await store.cancelReview(
                jobID: jobID,
                cancellation: .mcpClient(message: "Stop review")
            )
        }

        await interruptAccepted.wait()
        try await emitInterruptedTurn(
            transport,
            threadID: "route-thread",
            turnID: "turn-1",
            message: "Stop review"
        )
        await cleanupStarted.wait()
        let cancellation = try await cancel.value
        let result = try await review.value
        await replacementFactoryStarted.wait()
        guard case .acquiring(_, _, let replacementTask) = store.runtimeState else {
            Issue.record("Expected worker cleanup to leave replacement completion Store-owned.")
            return
        }

        #expect(cancellation.cancelled)
        #expect(result.core.lifecycle.status == .cancelled)
        #expect(store.reviewWorkerTasks[jobID] == nil)
        #expect(store.runtimeStopDetachedReviewWorkerTasks[jobID] == nil)
        #expect(factoryCallCount == 2)
        #expect(store.serverState != .running)

        await replacementFactoryGate.open()
        await replacementTask.value
        #expect(store.serverState == .running)
        await store.stop()
    }

    @Test func concurrentLiveCleanupFailuresShareOneRuntimeReplacement() async throws {
        let transport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        let unusedTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "route-thread-1",
            turnID: "turn-1"
        )
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "route-thread-2",
            turnID: "turn-2"
        )
        let cleanupGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "thread/backgroundTerminals/clean",
            gate: cleanupGate
        )
        await transport.holdNextIgnoringCancellation(
            method: "thread/backgroundTerminals/clean",
            gate: cleanupGate
        )
        try await enqueueRuntimeStartResponses(replacementTransport)
        try await enqueueLiveRouteReviewStartResponses(
            replacementTransport,
            threadID: "replacement-thread",
            turnID: "replacement-turn"
        )
        try await enqueueReviewCleanupResponses(replacementTransport)
        var transports = [transport, replacementTransport, unusedTransport]
        var factoryCallCount = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in
                factoryCallCount += 1
                return transports.removeFirst()
            }
        )
        await store.start()
        let first = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-cleanup-1"),
            admission: ReviewStartAdmission()
        )
        let second = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-cleanup-2"),
            admission: ReviewStartAdmission()
        )
        let firstCleanup = Task {
            do {
                try await store.backend.cleanupReview(first.run)
                return false
            } catch is ReviewRuntimeCloseFailure {
                return true
            } catch {
                return false
            }
        }
        let secondCleanup = Task {
            do {
                try await store.backend.cleanupReview(second.run)
                return false
            } catch is ReviewRuntimeCloseFailure {
                return true
            } catch {
                return false
            }
        }

        try #require(await waitUntil(timeout: .seconds(2)) {
            await transport.recordedRequests().filter {
                $0.method == "thread/backgroundTerminals/clean"
            }.count == 2
        })
        await transport.close()
        #expect(await firstCleanup.value)
        #expect(await secondCleanup.value)
        await waitForRuntimeLifecycleSettlement(store)
        #expect(factoryCallCount == 2)
        #expect(store.serverState == .running)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)

        let replacement = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-after-cleanup-replacement"),
            admission: ReviewStartAdmission()
        )
        try await store.backend.cleanupReview(replacement.run)
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        await store.stop()
    }

    @Test func liveTypedRecoveryPreparationRetainsOnlyItsExactSourceRoute() async throws {
        let source = FakeJSONRPCTransport()
        let replacement = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(source)
        try await enqueueRuntimeStartResponses(replacement)
        try await enqueueLiveRouteReviewStartResponses(
            source,
            threadID: "typed-source-thread",
            turnID: "typed-source-turn"
        )
        var transports = [source, replacement]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start()
        let attempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-typed-source"),
            admission: ReviewStartAdmission()
        )
        var staleRun = attempt.run
        staleRun.turnID = "stale-turn"
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await store.backend.prepareReviewRecovery(
                makeRecoveryCandidate(for: staleRun)
            )
        }

        let candidate = try await makeRecoveryCandidate(for: attempt.run)
        let prepared = try await store.backend.prepareReviewRecovery(candidate)
        let retainedHandoff = prepared.handoff
        #expect(prepared.receipt.sourceRun == attempt.run)
        #expect(prepared.receipt.sourceGeneration.rawValue == store.runtimeLifecycleAdmissionGeneration)
        #expect(store.liveReviewRecoveryRouteCountForTesting == 1)
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await store.backend.prepareReviewRecovery(candidate)
        }

        await store.restart()
        let replacementMethods = await replacement.recordedRequests().map(\.method)
        await #expect(throws: JSONRPC.Error.closed) {
            try await store.backend.discardReviewRecovery(prepared)
        }
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(store.liveReviewRecoveryRouteCountForTesting == 0)
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await retainedHandoff.consume()
        }
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await store.backend.discardReviewRecovery(prepared)
        }
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await store.backend.prepareReviewRecovery(
                makeRecoveryCandidate(for: attempt.run)
            )
        }
        #expect(await replacement.recordedRequests().map(\.method) == replacementMethods)
        await store.stop()
    }

    @Test func liveTypedRecoveryDiscardInvalidatesRetainedHandoffBeforeCleanup() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await enqueueLiveRouteReviewStartResponses(
            transport,
            threadID: "typed-discard-thread",
            turnID: "typed-discard-turn"
        )
        try await enqueueReviewCleanupResponses(transport)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start()
        let attempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-typed-discard"),
            admission: ReviewStartAdmission()
        )
        let candidate = try await makeRecoveryCandidate(for: attempt.run)
        let prepared = try await store.backend.prepareReviewRecovery(candidate)
        let retainedHandoff = prepared.handoff

        try await store.backend.discardReviewRecovery(prepared)

        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(store.liveReviewRecoveryRouteCountForTesting == 0)
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await retainedHandoff.consume()
        }
        let methodsAfterDiscard = await transport.recordedRequests().map(\.method)
        #expect(methodsAfterDiscard.filter { $0 == "thread/backgroundTerminals/clean" }.count == 1)
        #expect(methodsAfterDiscard.filter { $0 == "thread/unsubscribe" }.count == 1)
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await store.backend.discardReviewRecovery(prepared)
        }
        #expect(await transport.recordedRequests().map(\.method) == methodsAfterDiscard)
        await store.stop()
    }

    @Test func liveTypedRecoveryDestinationCommitsOnlyItsExactGeneration() async throws {
        let fixture = try await makeLiveTypedRecoveryFixture()
        let methodsBeforeStaging = await fixture.destination.recordedRequests().map(\.method)
        await #expect(throws: ReviewRecoveryStagingFailure.callerRetainsPreparedRecovery(
            message: "Review recovery destination generation \(fixture.destinationGeneration.successor().rawValue) is not active."
        )) {
            try await fixture.store.backend.stageReviewRecovery(
                fixture.prepared,
                destinationGeneration: fixture.destinationGeneration.successor(),
                request: fixture.request,
                admission: ReviewStartAdmission()
            )
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methodsBeforeStaging)
        let admission = ReviewStartAdmission()
        let staged = try await fixture.store.backend.stageReviewRecovery(
            fixture.prepared,
            destinationGeneration: fixture.destinationGeneration,
            request: fixture.request,
            admission: admission
        )
        let methodsAfterStaging = await fixture.destination.recordedRequests().map(\.method)
        await #expect(throws: ReviewRecoveryStagingFailure.backendOwnsRecovery(
            message: "Review recovery staging requires its exact route for attempt \(fixture.prepared.receipt.sourceRun.attemptID)."
        )) {
            try await fixture.store.backend.stageReviewRecovery(
                fixture.prepared,
                destinationGeneration: fixture.destinationGeneration.successor(),
                request: fixture.request,
                admission: ReviewStartAdmission()
            )
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methodsAfterStaging)
        let reconstructed = StagedReviewRecovery(
            receipt: staged.receipt,
            destinationGeneration: staged.destinationGeneration,
            attempt: staged.attempt,
            admission: staged.admission
        )
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await fixture.store.backend.commitReviewRecovery(reconstructed)
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methodsAfterStaging)
        try await fixture.store.backend.commitReviewRecovery(staged)
        #expect(fixture.store.liveReviewRecoveryRouteCountForTesting == 0)
        #expect(fixture.store.liveReviewAttemptRouteCountForTesting == 1)
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await fixture.store.backend.commitReviewRecovery(staged)
        }
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await fixture.store.backend.discardReviewRecovery(staged)
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methodsAfterStaging)
        try await fixture.store.backend.cleanupReview(staged.attempt.run)
        #expect(fixture.store.liveReviewAttemptRouteCountForTesting == 0)
        let sourceMethods = await fixture.source.recordedRequests().map(\.method)
        let destinationMethods = await fixture.destination.recordedRequests().map(\.method)
        #expect(sourceMethods.contains("thread/resume") == false)
        #expect(destinationMethods.filter { $0 == "thread/resume" }.count == 1)
        #expect(destinationMethods.filter { $0 == "turn/start" }.count == 1)
        await fixture.store.stop()
    }

    @Test func liveTypedRecoveryDestinationDiscardIsTerminalAndExact() async throws {
        let fixture = try await makeLiveTypedRecoveryFixture()
        let staged = try await fixture.store.backend.stageReviewRecovery(
            fixture.prepared,
            destinationGeneration: fixture.destinationGeneration,
            request: fixture.request,
            admission: ReviewStartAdmission()
        )
        try await staged.admission.recordCanonicalTerminal(
            .interrupted(.server(message: "Recovery superseded")),
            for: staged.attempt.run
        )
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await fixture.store.backend.commitReviewRecovery(staged)
        }
        try await fixture.store.backend.discardReviewRecovery(staged)
        #expect(fixture.store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(fixture.store.liveReviewRecoveryRouteCountForTesting == 0)
        let methods = await fixture.destination.recordedRequests().map(\.method)
        await #expect(throws: ReviewAttemptContractFailure.self) {
            try await fixture.store.backend.discardReviewRecovery(staged)
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methods)
        #expect(methods.filter { $0 == "thread/unsubscribe" }.count == 1)
        await fixture.store.stop()
    }

    @Test(arguments: [false, true])
    func liveTypedRecoveryDestinationCleansFailedStart(cancelAfterResume: Bool) async throws {
        let fixture = try await makeLiveTypedRecoveryFixture(
            outcomeUnknown: cancelAfterResume == false
        )
        let retainedHandoff = fixture.prepared.handoff
        let admission = ReviewStartAdmission()
        if cancelAfterResume {
            await fixture.destination.beforeReturningNextResponse(
                method: "thread/resume"
            ) {
                await admission.recordCancellation(.system())
            }
        }
        await #expect {
            try await fixture.store.backend.stageReviewRecovery(
                fixture.prepared,
                destinationGeneration: fixture.destinationGeneration,
                request: fixture.request,
                admission: admission
            )
        } throws: { error in
            guard case ReviewRecoveryStagingFailure.backendOwnsRecovery = error else {
                return false
            }
            return true
        }
        #expect(fixture.store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(fixture.store.liveReviewRecoveryRouteCountForTesting == 0)
        let methods = await fixture.destination.recordedRequests().map(\.method)
        #expect(methods.filter { $0 == "thread/resume" }.count == 1)
        #expect(methods.filter { $0 == "turn/start" }.count == (cancelAfterResume ? 0 : 1))
        #expect(methods.filter { $0 == "thread/unsubscribe" }.count == 1)
        #expect(methods.filter { $0 == "thread/backgroundTerminals/clean" }.count == 1)
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await retainedHandoff.consume()
        }
        await #expect(throws: ReviewRecoveryHandoffAlreadyConsumed.self) {
            try await fixture.store.backend.discardReviewRecovery(fixture.prepared)
        }
        #expect(await fixture.destination.recordedRequests().map(\.method) == methods)
        await fixture.store.stop()
    }

    @Test func liveLateInterruptNeverFallsThroughToReplacementRuntime() async throws {
        let sourceTransport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(sourceTransport)
        try await enqueueRuntimeStartResponses(replacementTransport)
        try await enqueueLiveRouteReviewStartResponses(
            sourceTransport,
            threadID: "late-interrupt-thread",
            turnID: "late-interrupt-turn"
        )
        try await enqueueLiveRouteReviewStartResponses(
            sourceTransport,
            threadID: "late-source-thread",
            turnID: "late-source-turn"
        )
        try await sourceTransport.enqueue(EmptyResponse(), for: "turn/interrupt")
        var transports = [sourceTransport, replacementTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start()
        let admission = ReviewStartAdmission()
        let attempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-late-interrupt"),
            admission: admission
        )

        var staleRun = attempt.run
        staleRun.turnID = "stale-turn"
        let staleAdmission = ReviewStartAdmission()
        try await staleAdmission.recordPreparedRecoveryRun(staleRun)
        try await staleAdmission.admitReviewStartDispatch(for: staleRun)
        try await staleAdmission.recordActiveRun(staleRun)
        let staleRequestEntered = AsyncGate()
        let staleRecovery = Task {
            try await staleAdmission.beginRecovery(
                staleRun,
                trigger: .recoverableNetworkLoss
            ) { request, reason in
                await staleRequestEntered.open()
                try await store.backend.interruptReview(request, reason: reason)
            }
        }
        await staleRequestEntered.wait()
        await #expect(throws: ReviewInterruptRequestFailure.self) {
            try await staleRecovery.value
        }
        #expect(await staleAdmission.currentPhase() == .active(staleRun))
        #expect(await sourceTransport.recordedRequests().map(\.method).contains("turn/interrupt") == false)

        let interruptAcknowledged = AsyncGate()
        let recovery = Task {
            try await admission.beginRecovery(
                attempt.run,
                trigger: .recoverableNetworkLoss
            ) { request, reason in
                try await store.backend.interruptReview(request, reason: reason)
                await interruptAcknowledged.open()
            }
        }
        await interruptAcknowledged.wait()
        #expect(await attempt.events.isFinished() == false)
        try await admission.recordCanonicalTerminal(.completed, for: attempt.run)
        _ = try await recovery.value
        #expect(await attempt.events.isFinished() == false)

        let lateAdmission = ReviewStartAdmission()
        let lateAttempt = try await store.backend.startReview(
            makeLiveRouteReviewStartRequest(jobID: "job-late-source"),
            admission: lateAdmission
        )
        await store.restart()
        #expect(store.liveReviewAttemptRouteCountForTesting == 2)

        let exactRequestEntered = AsyncGate()
        let exactRecovery = Task {
            try await lateAdmission.beginRecovery(
                lateAttempt.run,
                trigger: .recoverableNetworkLoss
            ) { request, reason in
                await exactRequestEntered.open()
                try await store.backend.interruptReview(request, reason: reason)
            }
        }
        await exactRequestEntered.wait()
        try await lateAdmission.recordConnectionTerminal(
            .connection("Source runtime closed."),
            for: lateAttempt.run
        )
        _ = try await exactRecovery.value

        let replacementMethods = await replacementTransport.recordedRequests().map(\.method)
        #expect(replacementMethods.contains("turn/interrupt") == false)
        for run in [attempt.run, lateAttempt.run] {
            await #expect(throws: JSONRPC.Error.closed) {
                try await store.backend.cleanupReview(run)
            }
        }
        #expect(store.liveReviewAttemptRouteCountForTesting == 0)
        #expect(await replacementTransport.recordedRequests().map(\.method) == replacementMethods)
        await store.stop()
    }

    @Test func liveStoreReportsMCPPortOwnerWhenEndpointPortInUseAndDoesNotLaunchAppServer() async throws {
        let homeURL = try temporaryHome()
        let port = 54321

        var didLaunchAppServer = false
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(mcpHost: "127.0.0.1", mcpPort: port),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, configuration in
                NoopMCPHTTPServer(endpoint: configuration.url())
            },
            mcpPortOwnerResolver: { configuration in
                #expect(configuration.port == port)
                return .init(
                    processIdentifier: 98695,
                    command: "/Applications/CodexReviewMonitor.app/Contents/MacOS/CodexReviewMonitor"
                )
            },
            mcpHTTPServerBindChecker: { configuration in
                throw CodexReviewMCPHTTPServer.Error.addressInUse(
                    host: configuration.host,
                    port: configuration.port
                )
            },
            transportFactory: { _ in
                didLaunchAppServer = true
                return FakeJSONRPCTransport()
            }
        )

        await store.start(forceRestartIfNeeded: true)

        #expect(didLaunchAppServer == false)
        guard case .failed(let message) = store.serverState else {
            Issue.record("Expected failed server state.")
            return
        }
        #expect(message.contains("MCP endpoint http://127.0.0.1:\(port)/mcp is already in use by PID 98695"))
        #expect(message.contains("/Applications/CodexReviewMonitor.app/Contents/MacOS/CodexReviewMonitor"))
        #expect(message.contains("Quit that process or change the MCP port in Settings"))
    }

    @Test func liveStoreReportsMCPPortInUseWhenOwnerCannotBeResolved() async throws {
        let homeURL = try temporaryHome()
        let port = 54322

        var didLaunchAppServer = false
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(mcpHost: "127.0.0.1", mcpPort: port),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, configuration in
                NoopMCPHTTPServer(endpoint: configuration.url())
            },
            mcpPortOwnerResolver: { _ in nil },
            mcpHTTPServerBindChecker: { configuration in
                throw CodexReviewMCPHTTPServer.Error.addressInUse(
                    host: configuration.host,
                    port: configuration.port
                )
            },
            transportFactory: { _ in
                didLaunchAppServer = true
                return FakeJSONRPCTransport()
            }
        )

        await store.start(forceRestartIfNeeded: true)

        #expect(didLaunchAppServer == false)
        guard case .failed(let message) = store.serverState else {
            Issue.record("Expected failed server state.")
            return
        }
        #expect(message.contains("MCP endpoint http://127.0.0.1:\(port)/mcp is already in use."))
        #expect(message.contains("by PID") == false)
    }

    @Test func liveStoreLoadsPersistedRegistryAccountKind() throws {
        let homeURL = try temporaryHome()
        try writeRegistryRecords(
            homeURL: homeURL,
            activeAccountKey: nil,
            records: [
                [
                    "accountKey": "review@example.com",
                    "kind": "chatgpt",
                    "email": "review@example.com",
                    "planType": "pro",
                ],
                [
                    "accountKey": "api-key",
                    "kind": "apiKey",
                    "email": "API Key",
                    "planType": "pro",
                ],
            ]
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )

        let reviewAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "review@example.com"
        })
        let providerAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "api-key"
        })

        #expect(reviewAccount.kind == .chatGPT)
        #expect(reviewAccount.capabilities.supportsRateLimitRefresh)
        #expect(providerAccount.kind == .apiKey)
        #expect(providerAccount.capabilities.supportsRateLimitRefresh == false)
    }

    @Test func liveStoreInfersMissingPersistedRegistryKind() throws {
        let homeURL = try temporaryHome()
        try writeRegistryRecords(
            homeURL: homeURL,
            activeAccountKey: nil,
            records: [
                [
                    "accountKey": "review@example.com",
                    "email": "review@example.com",
                    "planType": "pro",
                ],
                [
                    "accountKey": "api-key",
                    "email": "API Key",
                    "planType": "pro",
                ],
                [
                    "accountKey": "amazon-bedrock",
                    "email": "Amazon Bedrock",
                    "planType": "pro",
                ],
            ]
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )

        let reviewAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "review@example.com"
        })
        let apiKeyAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "api-key"
        })
        let bedrockAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "amazon-bedrock"
        })

        #expect(reviewAccount.kind == .chatGPT)
        #expect(reviewAccount.capabilities.supportsRateLimitRefresh)
        #expect(apiKeyAccount.kind == .apiKey)
        #expect(apiKeyAccount.capabilities.supportsRateLimitRefresh == false)
        #expect(bedrockAccount.kind == .amazonBedrock)
        #expect(bedrockAccount.capabilities.supportsRateLimitRefresh == false)
    }

    @Test func liveStoreSkipsRateLimitRefreshForUnsupportedActiveAccount() async throws {
        let homeURL = try temporaryHome()
        try writeRegistryRecords(
            homeURL: homeURL,
            activeAccountKey: "api-key",
            records: [
                [
                    "accountKey": "api-key",
                    "kind": "chatgpt",
                    "email": "API Key",
                    "planType": "pro",
                    "lastRateLimitFetchAt": 1_800_000_000,
                    "lastRateLimitError": "Stale ChatGPT rate-limit failure.",
                    "cachedRateLimits": [
                        [
                            "windowDurationMinutes": 300,
                            "usedPercent": 40,
                        ],
                    ],
                ],
            ]
        )
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        let staleAccount = try #require(store.auth.selectedAccount)
        #expect(staleAccount.kind == .chatGPT)
        #expect(staleAccount.rateLimits.first?.usedPercent == 40)
        #expect(staleAccount.lastRateLimitFetchAt != nil)
        #expect(staleAccount.lastRateLimitError == "Stale ChatGPT rate-limit failure.")

        await store.start(forceRestartIfNeeded: true)
        await transport.waitForRequestCount(4)
        await store.refreshAccountRateLimits(accountKey: "api-key")
        await Task.yield()

        let reconciledAccount = try #require(store.auth.selectedAccount)
        #expect(reconciledAccount === staleAccount)
        #expect(reconciledAccount.kind == .apiKey)
        #expect(reconciledAccount.capabilities.supportsRateLimitRefresh == false)
        #expect(reconciledAccount.rateLimits.isEmpty)
        #expect(reconciledAccount.lastRateLimitFetchAt == nil)
        #expect(reconciledAccount.lastRateLimitError == nil)
        #expect(await transport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
            "config/read",
            "model/list",
        ])
    }

    @Test func liveStoreSignsInWithAPIKeyWithoutRetainingTheSecret() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.apiKey,
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        let sentinel = "sk-sensitive-host-sentinel"

        await store.start(forceRestartIfNeeded: true)
        await store.signIn(apiKey: try CodexReviewAPIKey(validating: sentinel))

        let account = try #require(store.auth.selectedAccount)
        #expect(account.accountKey == "api-key")
        #expect(account.kind == .apiKey)
        #expect(account.capabilities.supportsRateLimitRefresh == false)
        #expect(store.auth.errorMessage?.contains(sentinel) != true)
        #expect(try activeAccountKey(homeURL: homeURL) == "api-key")
        let registry = try Data(contentsOf: homeURL
            .appendingPathComponent(".codex_review/accounts/registry.json"))
        #expect(String(decoding: registry, as: UTF8.self).contains(sentinel) == false)

        let requests = await transport.recordedRequests()
        let methods = requests.map(\.method)
        #expect(methods.filter { $0 == "account/login/start" }.count == 1)
        #expect(methods.contains("account/rateLimits/read") == false)
        let login = try #require(requests.first { $0.method == "account/login/start" })
        let params = try #require(JSONSerialization.jsonObject(with: login.params) as? [String: Any])
        #expect(params["type"] as? String == "apiKey")
        #expect(params["apiKey"] as? String == sentinel)
    }

    @Test func liveStoreRejectsDuplicateAPIKeyBeforeDispatch() async throws {
        let homeURL = try temporaryHome()
        try writeRegistryRecords(
            homeURL: homeURL,
            activeAccountKey: "api-key",
            records: [[
                "accountKey": "api-key",
                "kind": "apiKey",
                "email": "API Key",
            ]]
        )
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        let sentinel = "sk-duplicate-sensitive-sentinel"

        await store.start(forceRestartIfNeeded: true)
        await store.signIn(apiKey: try CodexReviewAPIKey(validating: sentinel))

        #expect(failedMessage(from: store.auth.phase) == "An API key account is already added.")
        #expect(store.auth.errorMessage?.contains(sentinel) != true)
        let requests = await transport.recordedRequests()
        #expect(requests.contains {
            $0.method == "account/login/start"
        } == false)
    }

    @Test func liveStoreAddsAPIKeyWithoutSwitchingTheActiveAccount() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(mainTransport, accountEmail: "active@example.com")
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Response.apiKey,
            for: "account/login/start"
        )
        try await loginTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount(apiKey: try CodexReviewAPIKey(validating: "sk-add-account"))

        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.persistedActiveAccountKey == "active@example.com")
        #expect(store.auth.persistedAccounts.contains {
            $0.accountKey == "api-key" && $0.kind == .apiKey
        })
        let loginMethods = await loginTransport.recordedRequests().map(\.method)
        #expect(loginMethods == [
            "initialize",
            "account/login/start",
            "account/read",
        ])
        #expect(await loginTransport.isClosedForTesting())
        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
    }

    @Test func liveStoreConfirmedAPIKeyLoginWinsOverLateCancellation() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.apiKey,
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)

        let apiKey = try CodexReviewAPIKey(validating: "sk-held")
        let login = Task { @MainActor in
            await store.signIn(apiKey: apiKey)
        }
        await transport.waitForActiveRequests(method: "account/login/start")
        #expect(store.auth.isAuthenticating)
        let notificationReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(notificationReceipt)
        let cancellation = Task { @MainActor in
            await store.cancelAuthentication()
        }
        await requestGate.open()
        await login.value
        await cancellation.value

        #expect(store.auth.selectedAccount?.kind == .apiKey)
        #expect(store.auth.persistedActiveAccountKey == "api-key")
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods.filter {
            $0 == "account/login/start"
        }.count == 1)
        #expect(methods.filter {
            $0 == "account/read"
        }.count == 2)
    }

    @Test func liveStoreReconcilesOutcomeUnknownAPIKeyLoginWithoutResendingSecret() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        await transport.enqueueFailure(
            .closed,
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .apiKey),
            for: "account/read"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.signIn(apiKey: try CodexReviewAPIKey(validating: "sk-outcome-unknown"))

        #expect(store.auth.selectedAccount?.kind == .apiKey)
        #expect(store.auth.errorMessage == nil)
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods.filter {
            $0 == "account/login/start"
        }.count == 1)
        #expect(methods.filter {
            $0 == "account/read"
        }.count == 2)
    }

    @Test func liveStoreFailsPrimaryRuntimeWhenAPIKeyOutcomeCannotBeRead() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        await transport.enqueueFailure(.closed, for: "account/login/start")
        await transport.enqueueFailure(.closed, for: "account/read")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.signIn(apiKey: try CodexReviewAPIKey(validating: "sk-unresolved"))

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(failedMessage(from: store.auth.phase) == "API key sign-in could not be confirmed.")
        #expect(store.auth.errorMessage?.contains("sk-unresolved") != true)
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods.filter {
            $0 == "account/login/start"
        }.count == 1)
    }

    @Test func liveStoreBoundsCancellationOfHeldAPIKeyRequest() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.apiKey,
            for: "account/login/start"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let apiKey = try CodexReviewAPIKey(validating: "sk-held-cancellation")
        let login = Task { @MainActor in await store.signIn(apiKey: apiKey) }
        await transport.waitForActiveRequests(method: "account/login/start")

        let startedAt = ContinuousClock.now
        await store.cancelAuthentication()
        let elapsed = startedAt.duration(to: .now)

        #expect(elapsed < .seconds(1))
        #expect(store.auth.isAuthenticating == false)
        await requestGate.open()
        await login.value
    }

    @Test func liveStoreInvalidatesPrimaryRuntimeWhenCancelledBeforeLoginChallenge() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let sharedAuthURL = codexHomeURL.appendingPathComponent("auth.json")
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        let priorAuth = try savedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        try priorAuth.write(to: sharedAuthURL)
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-outcome-unknown",
                authURL: "https://auth.invalid/pre-challenge",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            externalURLOpener: externalURLOpener.open,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.signIn() }
        await transport.waitForActiveRequests(method: "account/login/start")

        await store.cancelAuthentication()
        let didFailRuntime = await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        }
        try Data("{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8).write(to: sharedAuthURL)
        try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await requestGate.open()
        await login.value
        let didCloseRuntime = await waitUntil(timeout: .seconds(2)) {
            await transport.isClosedForTesting()
        }
        let didRestorePriorAuth = await waitUntil(timeout: .seconds(2)) {
            (try? Data(contentsOf: sharedAuthURL)) == priorAuth
        }

        #expect(didFailRuntime)
        #expect(didCloseRuntime)
        #expect(didRestorePriorAuth)
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.persistedActiveAccountKey == "active@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["active@example.com"])
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/login/start" } == 1)
        #expect(externalURLOpener.openedURLs.isEmpty)
    }

    @Test func liveStoreInvalidatesPrimaryRuntimeWhenLoginStartOutcomeIsUnknown() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        await transport.enqueueRawResponse(
            Data("{\"type\":\"chatgpt\"}".utf8),
            for: "account/login/start"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)

        await store.signIn()

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func liveStoreOwnsLoginCompletionThatPrecedesChallengeResponse() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let sharedAuthURL = codexHomeURL.appendingPathComponent("auth.json")
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        let priorAuth = try savedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        try priorAuth.write(to: sharedAuthURL)
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-completed-before-challenge",
                authURL: "https://auth.invalid/completed-before-challenge",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Cancel.Response(status: "notFound"),
            for: "account/login/cancel"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            externalURLOpener: externalURLOpener.open,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.signIn() }
        await transport.waitForActiveRequests(method: "account/login/start")
        try Data("{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8).write(to: sharedAuthURL)
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-completed-before-challenge",
                success: true
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)

        await requestGate.open()
        await login.value
        await store.cancelAuthentication()
        let didFailRuntime = await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        }
        try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        let didCloseRuntime = await waitUntil(timeout: .seconds(2)) {
            await transport.isClosedForTesting()
        }
        let didRestorePriorAuth = await waitUntil(timeout: .seconds(2)) {
            (try? Data(contentsOf: sharedAuthURL)) == priorAuth
        }

        #expect(didFailRuntime)
        #expect(didCloseRuntime)
        #expect(didRestorePriorAuth)
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.persistedActiveAccountKey == "active@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["active@example.com"])
        #expect(externalURLOpener.openedURLs.isEmpty)
    }

    @Test func liveStoreReplaysSuccessfulLoginNotificationsThatPrecedeChallengeResponse() async throws {
        let homeURL = try temporaryHome()
        let sharedAuthURL = homeURL
            .appendingPathComponent(".codex_review", isDirectory: true)
            .appendingPathComponent("auth.json")
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-completed-before-challenge",
                authURL: "https://auth.invalid/early-success",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let sessions = FakeWebAuthenticationSessions()
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: sessions.makeSession,
            externalURLOpener: externalURLOpener.open,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.signIn() }
        await transport.waitForActiveRequests(method: "account/login/start")
        try FileManager.default.createDirectory(
            at: sharedAuthURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{\"tokens\":{\"id_token\":\"new\"}}".utf8).write(to: sharedAuthURL)
        _ = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-completed-before-challenge",
                success: true
            )
        )
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)

        await requestGate.open()
        await login.value

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.persistedActiveAccountKey == "new@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["new@example.com"])
        #expect(sessions.createdSessionCount == 0)
        #expect(externalURLOpener.openedURLs.isEmpty)
    }

    @Test func liveStoreReplaysLoginFailureThatPrecedesChallengeResponse() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-failed-before-challenge",
                authURL: "https://auth.invalid/early-failure-without-cancellation",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Cancel.Response(status: "notFound"),
            for: "account/login/cancel"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let sessions = FakeWebAuthenticationSessions()
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: sessions.makeSession,
            externalURLOpener: externalURLOpener.open,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.signIn() }
        await transport.waitForActiveRequests(method: "account/login/start")
        let failureReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-failed-before-challenge",
                success: false,
                error: "Login failed before challenge."
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(failureReceipt)

        await requestGate.open()
        await login.value

        #expect(store.serverState == .running)
        #expect(failedMessage(from: store.auth.phase) == "Login failed before challenge.")
        #expect(sessions.createdSessionCount == 0)
        #expect(externalURLOpener.openedURLs.isEmpty)
        await store.cancelAuthentication()
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/login/cancel"
        } == 0)
    }

    @Test func liveStoreKeepsRuntimeWhenStagedLoginFailureWinsCancellation() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-failed-before-challenge",
                authURL: "https://auth.invalid/early-failure",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Cancel.Response(status: "notFound"),
            for: "account/login/cancel"
        )
        let requestGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: requestGate
        )
        let cancelGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/cancel",
            gate: cancelGate
        )
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            externalURLOpener: externalURLOpener.open,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.signIn() }
        await transport.waitForActiveRequests(method: "account/login/start")
        let failureReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-failed-before-challenge",
                success: false,
                error: "Login failed before challenge."
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(failureReceipt)

        let cancellation = Task { @MainActor in await store.cancelAuthentication() }
        await Task.yield()
        await requestGate.open()
        await login.value
        await transport.waitForActiveRequests(method: "account/login/cancel")
        await store.cancelAuthentication()
        #expect(failedMessage(from: store.auth.phase) == "Login failed before challenge.")
        await cancelGate.open()
        await cancellation.value

        #expect(store.serverState == .running)
        #expect(failedMessage(from: store.auth.phase) == "Login failed before challenge.")
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/login/cancel"
        } == 1)
        #expect(externalURLOpener.openedURLs.isEmpty)
    }

    @Test func staleStagedLoginFailureCannotOverwriteReplacementAuthentication() async throws {
        let firstTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(firstTransport)
        try await firstTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "stale-login",
                authURL: "https://auth.invalid/stale",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        let staleChallengeGate = AsyncGate()
        await firstTransport.holdNextIgnoringCancellation(
            method: "account/login/start",
            gate: staleChallengeGate
        )
        let replacementTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(replacementTransport)
        try await replacementTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "replacement-login",
                authURL: "https://auth.invalid/replacement",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await replacementTransport.enqueue(
            AppServerAPI.Account.Login.Cancel.Response(),
            for: "account/login/cancel"
        )
        var transports = [firstTransport, replacementTransport]
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            externalURLOpener: externalURLOpener.open,
            shutdownCleanupTimeout: .milliseconds(20),
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start(forceRestartIfNeeded: true)
        let staleLogin = Task { @MainActor in await store.signIn() }
        await firstTransport.waitForActiveRequests(method: "account/login/start")
        let staleFailureReceipt = try await firstTransport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "stale-login",
                success: false,
                error: "Stale login failed."
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(staleFailureReceipt)

        await store.cancelAuthentication()
        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        await store.restart()
        await store.signIn()
        #expect(store.auth.isAuthenticating)

        await staleChallengeGate.open()
        await staleLogin.value
        await Task.yield()

        #expect(store.serverState == .running)
        #expect(store.auth.isAuthenticating)
        #expect(failedMessage(from: store.auth.phase) != "Stale login failed.")
        #expect(externalURLOpener.openedURLs.map(\.absoluteString) == [
            "https://auth.invalid/replacement",
        ])
        await store.cancelAuthentication()
    }

    @Test func liveStoreKeepsPrimaryRuntimeForDefinitiveLoginStartRejection() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        await transport.enqueueFailure(
            .responseError(code: -32603, message: "Login unavailable."),
            for: "account/login/start"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)

        await store.signIn()

        #expect(store.serverState == .running)
        #expect(failedMessage(from: store.auth.phase) == "Login unavailable.")
    }

    @Test func liveStoreCancelsLoginWhenAuthenticationSessionIsClosed() async throws {
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-1",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        #expect(store.auth.isAuthenticating)

        await session.closeFromAuthenticationWindow()
        await transport.waitForRequestCount(6)
        await waitUntil { store.auth.isAuthenticating == false }

        #expect(store.auth.isAuthenticating == false)
        #expect(store.auth.selectedAccount == nil)
        #expect(store.auth.phase == .signedOut)
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods == [
            "initialize",
            "account/read",
            "config/read",
            "model/list",
            "account/login/start",
            "account/login/cancel",
        ])
    }

    @Test func liveStoreSessionCloseRevokesInFlightPrimaryAccountUpdate() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-window-closed",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()

        let readGate = AsyncGate()
        await transport.holdNext(method: "account/read", gate: readGate)
        let receipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(method: "account/read")

        let cancelGate = AsyncGate()
        await transport.holdNext(method: "account/login/cancel", gate: cancelGate)
        await session.closeFromAuthenticationWindow()
        await transport.waitForActiveRequests(method: "account/login/cancel")
        await readGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(receipt)

        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "cancelled@example.com" } == false)

        await cancelGate.open()
        await waitUntil { store.auth.isAuthenticating == false }
    }

    @Test func liveStoreLoginStartInvalidatesOlderUnscopedAccountRead() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "stale@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let readGate = AsyncGate()
        await transport.holdNext(method: "account/read", gate: readGate)
        _ = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(method: "account/read")
        let queuedReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )

        let login = Task { @MainActor in await store.addAccount() }
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        await readGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(queuedReceipt)

        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "stale@example.com" } == false)
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/read" } == 2)
        await login.value
    }

    @Test func liveStoreLoginStartInvalidatesOlderExplicitAuthRefresh() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "stale@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let refreshGate = AsyncGate()
        await transport.holdNext(method: "account/read", gate: refreshGate)
        let refresh = Task { @MainActor in await store.refreshAuthentication() }
        await transport.waitForActiveRequests(method: "account/read")
        let login = Task { @MainActor in await store.addAccount() }
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        await refreshGate.open()
        await refresh.value

        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "stale@example.com" } == false)
        await login.value
    }

    @Test func liveAuthMetadataRefreshPreservesCachedRateLimitState() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(
            transport,
            accountEmail: "active@example.com"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "active@example.com", planType: "team")
            ),
            for: "account/read"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let account = try #require(store.auth.selectedAccount)
        let initialFetchedAt = try #require(account.lastRateLimitFetchAt)
        #expect(account.rateLimits.first?.usedPercent == 10)
        #expect(account.lastRateLimitError == nil)

        await store.refreshAuthentication()

        #expect(store.auth.selectedAccount === account)
        #expect(account.planType == "team")
        #expect(account.rateLimits.first?.usedPercent == 10)
        #expect(account.lastRateLimitFetchAt == initialFetchedAt)
        #expect(account.lastRateLimitError == nil)
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/rateLimits/read"
        } == 1)
        let reloadedAfterMetadataRefresh = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )
        let persistedAfterMetadataRefresh = try #require(
            reloadedAfterMetadataRefresh.auth.selectedAccount
        )
        #expect(persistedAfterMetadataRefresh.rateLimits.first?.usedPercent == 10)
        #expect(persistedAfterMetadataRefresh.lastRateLimitFetchAt == initialFetchedAt)
        #expect(persistedAfterMetadataRefresh.lastRateLimitError == nil)

        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "active@example.com", planType: "team")
            ),
            for: "account/read"
        )
        await transport.enqueueFailure(
            .responseError(code: -32603, message: "Rate limits unavailable."),
            for: "account/rateLimits/read"
        )
        let receipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(receipt)

        #expect(account.rateLimits.first?.usedPercent == 10)
        #expect(account.lastRateLimitFetchAt != nil)
        #expect(account.lastRateLimitError?.contains("Rate limits unavailable.") == true)
        let reloadedAfterRateFailure = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )
        let persistedAfterRateFailure = try #require(
            reloadedAfterRateFailure.auth.selectedAccount
        )
        #expect(persistedAfterRateFailure.rateLimits.first?.usedPercent == 10)
        #expect(persistedAfterRateFailure.lastRateLimitFetchAt != nil)
        #expect(persistedAfterRateFailure.lastRateLimitError?.contains(
            "Rate limits unavailable."
        ) == true)
    }

    @Test func liveStoreCancelsLoginWhenAuthenticationSessionSetupFails() async throws {
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-1",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: { _, _, _, _ in
                throw CodexReviewAPI.Error.io("Authentication presentation failed.")
            },
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        await transport.waitForRequestCount(6)

        #expect(failedMessage(from: store.auth.phase) == "Authentication presentation failed.")
        #expect(await transport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
            "config/read",
            "model/list",
            "account/login/start",
            "account/login/cancel",
        ])
    }

    @Test func liveStoreHostFailureOwnerWinsOverConcurrentLoginFailureNotification() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-misconfigured",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "mismatched.callback.scheme")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let cancelGate = AsyncGate()
        await transport.holdNext(method: "account/login/cancel", gate: cancelGate)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let login = Task { @MainActor in await store.addAccount() }
        await transport.waitForActiveRequests(method: "account/login/cancel")
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-misconfigured",
                success: false,
                error: "Login was not completed"
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        await cancelGate.open()
        await login.value

        #expect(failedMessage(from: store.auth.phase) == "Authentication callback is misconfigured.")
    }

    @Test func livePrimaryLoginCompletionRequiresExactNonNullChallenge() async throws {
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()

        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: nil, success: false, error: "missing identity")
        )
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-stale", success: false, error: "stale identity")
        )
        try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForRequestCount(6)

        #expect(session.isCancelled == false)
        #expect(store.auth.selectedAccount == nil)

        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await waitUntil {
            store.auth.selectedAccount?.accountKey == "new@example.com"
                && store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20
        }

        #expect(session.isCancelled)
        #expect(await transport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
            "config/read",
            "model/list",
            "account/login/start",
            "account/read",
            "account/read",
            "account/rateLimits/read",
        ])
    }

    @Test func livePrimaryLoginFailurePublishesAndReleasesTheOperation() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        for loginID in ["login-failed", "login-retry"] {
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
                ),
                for: "account/login/start"
            )
        }
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let firstSession = await sessions.waitForSession()
        await firstSession.waitUntilWaitingForCallback()
        let receipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-failed",
                success: false,
                error: "Authentication rejected."
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(receipt)

        #expect(failedMessage(from: store.auth.phase) == "Authentication rejected.")
        await store.addAccount()
        let retrySession = await sessions.waitForSession()
        await retrySession.waitUntilWaitingForCallback()

        #expect(sessions.createdSessionCount == 2)
        #expect(retrySession !== firstSession)
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/login/start" } == 2)
        await store.cancelAuthentication()
    }

    @Test func livePrimaryLoginPreservesAccountUpdateReceivedAfterItsSnapshot() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        for (email, usedPercent) in [("first@example.com", 10), ("latest@example.com", 20)] {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(
                    account: .chatGPT(email: email, planType: "plus")
                ),
                for: "account/read"
            )
            try await transport.enqueue(
                AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                    limitID: "codex",
                    primary: .init(usedPercent: usedPercent, windowDurationMins: 300)
                )),
                for: "account/rateLimits/read"
            )
        }
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )

        let firstRateLimitGate = AsyncGate()
        await transport.holdNext(method: "account/rateLimits/read", gate: firstRateLimitGate)
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        let latestReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await firstRateLimitGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(latestReceipt)

        #expect(store.auth.selectedAccount?.accountKey == "latest@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20)
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/read" } == 3)
    }

    @Test func livePrimaryCallbackCompletionIgnoresItsDuplicateSuccessNotification() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/callback-success",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Complete.Response(), for: "account/login/complete")
        for _ in 0..<2 {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(
                    account: .chatGPT(email: "new@example.com", planType: "plus")
                ),
                for: "account/read"
            )
            try await transport.enqueue(
                AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                    limitID: "codex",
                    primary: .init(usedPercent: 20, windowDurationMins: 300)
                )),
                for: "account/rateLimits/read"
            )
        }
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let rateLimitGate = AsyncGate()
        await transport.holdNext(method: "account/rateLimits/read", gate: rateLimitGate)
        session.complete(with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!)
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
        let duplicateFailureReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-current",
                success: false,
                error: "Late duplicate failure."
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(
            duplicateFailureReceipt
        )
        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")

        await store.cancelAuthentication()
        _ = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["new@example.com"])
        #expect(store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20)
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/login/cancel"
        } == 0)
        await rateLimitGate.open()
        #expect(store.serverState == .running)
    }

    @Test func livePrimaryNotificationCommitWinsHeldCallbackSnapshot() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/notification-wins",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        for _ in 0..<2 {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(
                    account: .chatGPT(email: "new@example.com", planType: "plus")
                ),
                for: "account/read"
            )
        }
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let callbackReadGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: callbackReadGate
        )
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        await transport.waitForActiveRequests(method: "account/read")
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20)
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
        await callbackReadGate.open()
        await Task.yield()
        #expect(store.serverState == .running)
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["new@example.com"])
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/read"
        } == 3)
    }

    @Test func livePrimaryNotificationCommitKeepsScopeFromCallbackLoser() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/callback-preempts-notification",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        for _ in 0..<2 {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(
                    account: .chatGPT(email: "new@example.com", planType: "plus")
                ),
                for: "account/read"
            )
        }
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 30, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let callbackReadGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: callbackReadGate
        )
        let notificationRateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: notificationRateLimitGate
        )
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        await transport.waitForActiveRequests(method: "account/read")
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.isEmpty == true)

        await callbackReadGate.open()
        await Task.yield()
        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.isEmpty == true)

        await notificationRateLimitGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)
        #expect(store.serverState == .running)
        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.rateLimits.first?.usedPercent == 30
        })
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
    }

    @Test(arguments: [false, true])
    func livePrimaryCallbackCommitIgnoresPreemptedNotificationReadFailure(
        readFails: Bool
    ) async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/callback-preempts-read",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        if readFails {
            await transport.enqueueFailure(
                .responseError(code: -32603, message: "Stale account read failed."),
                for: "account/read"
            )
        } else {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(),
                for: "account/read"
            )
        }
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 30, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let callbackReadGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: callbackReadGate
        )
        let notificationReadGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: notificationReadGate
        )
        let callbackRateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: callbackRateLimitGate
        )
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        await transport.waitForActiveRequests(method: "account/read")
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(
            method: "account/read",
            count: 2
        )

        await callbackReadGate.open()
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")

        await notificationReadGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)
        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")

        await callbackRateLimitGate.open()
        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.rateLimits.first?.usedPercent == 30
        })
    }

    @Test func livePrimaryCallbackCommitRejectsEarlierScopedAccountRefresh() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/callback-wins",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        for (email, usedPercent) in [
            ("stale@example.com", 10),
            ("new@example.com", 30),
        ] {
            try await transport.enqueue(
                AppServerAPI.Account.Read.Response(
                    account: .chatGPT(email: email, planType: "plus")
                ),
                for: "account/read"
            )
            try await transport.enqueue(
                AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                    limitID: "codex",
                    primary: .init(
                        usedPercent: usedPercent,
                        windowDurationMins: 300
                    )
                )),
                for: "account/rateLimits/read"
            )
        }
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let staleRateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: staleRateLimitGate
        )
        let callbackRateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: callbackRateLimitGate
        )
        let staleAccountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(method: "account/rateLimits/read")

        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.accountKey == "new@example.com"
        })
        await transport.waitForActiveRequests(
            method: "account/rateLimits/read",
            count: 2
        )
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")

        await staleRateLimitGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(
            staleAccountUpdateReceipt
        )

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.isEmpty == true)
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["new@example.com"])
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
        await callbackRateLimitGate.open()
        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.rateLimits.first?.usedPercent == 30
        })
    }

    @Test func livePrimaryCallbackRejectsSnapshotWithoutActiveAccount() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-missing-account",
                authURL: "https://auth.invalid/missing-account",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(),
            for: "account/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func livePrimaryCallbackCommitSurvivesRuntimeTeardownDuringEnrichment() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/callback-teardown",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let rateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: rateLimitGate
        )
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.selectedAccount?.accountKey == "new@example.com")

        let stopping = Task { @MainActor in await store.stop() }
        await Task.yield()
        await rateLimitGate.open()
        await stopping.value

        #expect(store.serverState == .stopped)
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["new@example.com"])
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
    }

    @Test func isolatedCallbackCommitKeepsCleanupOwnedDuringEnrichment() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(
            mainTransport,
            accountEmail: "active@example.com"
        )
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(
            AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"),
            for: "initialize"
        )
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-new",
                authURL: "https://auth.invalid/isolated-callback",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Complete.Response(),
            for: "account/login/complete"
        )
        try await loginTransport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await loginTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(
                    at: codexHomeURL,
                    withIntermediateDirectories: true
                )
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let rateLimitGate = AsyncGate()
        await loginTransport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: rateLimitGate
        )
        session.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=current")!
        )
        await loginTransport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.persistedAccounts.contains {
            $0.accountKey == "new@example.com"
        })

        await store.cancelAuthentication()

        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(await loginTransport.isClosedForTesting())
        #expect(FileManager.default.fileExists(
            atPath: resolvedIsolatedCodexHomeURL.path
        ) == false)
        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        let newAccount = try #require(store.auth.persistedAccounts.first {
            $0.accountKey == "new@example.com"
        })
        #expect(newAccount.rateLimits.isEmpty)
        #expect(newAccount.lastRateLimitError == nil)
    }

    @Test func livePrimaryLoginSuccessInvalidatesRuntimeWhenAccountReadFails() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://auth.invalid/account-read-failure",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        await transport.enqueueFailure(
            .responseError(code: -32603, message: "Account unavailable."),
            for: "account/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-current", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        _ = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func liveStorePrimaryCancellationRejectsQueuedAccountUpdate() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "marker@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 42, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await transport.waitForNotificationStreamCount(1)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()

        let firstReadGate = AsyncGate()
        await transport.holdNext(method: "account/read", gate: firstReadGate)
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await transport.waitForActiveRequests(method: "account/read")
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())

        await store.cancelAuthentication()
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await firstReadGate.open()

        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.accountKey == "marker@example.com"
                && store.auth.selectedAccount?.rateLimits.first?.usedPercent == 42
        })
        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "cancelled@example.com" } == false)
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/read" } == 3)
    }

    @Test func liveStorePrimaryCancellationRejectsQueuedRateLimitUpdate() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.signIn()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let readGate = AsyncGate()
        await transport.holdNext(method: "account/read", gate: readGate)
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await transport.waitForActiveRequests(method: "account/read")
        let rateReceipt = try await transport.emitServerNotification(
            method: "account/rateLimits/updated",
            params: TestRateLimitsUpdatedNotification(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 88, windowDurationMins: 300)
            ))
        )

        await store.cancelAuthentication()
        await readGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(rateReceipt)

        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.first?.usedPercent == 10)
        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "cancelled@example.com" } == false)
    }

    @Test func liveStoreDiscardsRateLimitFailureAfterAuthenticationGenerationAdvances() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        await transport.enqueueFailure(
            .responseError(code: -32603, message: "Rate limits unavailable."),
            for: "account/rateLimits/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-current",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let rateLimitGate = AsyncGate()
        await transport.holdNext(method: "account/rateLimits/read", gate: rateLimitGate)
        let refresh = Task { @MainActor in
            await store.refreshAccountRateLimits(accountKey: "active@example.com")
        }
        await transport.waitForActiveRequests(method: "account/rateLimits/read")

        let login = Task { @MainActor in await store.signIn() }
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await rateLimitGate.open()
        await refresh.value

        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.first?.usedPercent == 10)
        #expect(store.auth.selectedAccount?.lastRateLimitError == nil)

        await store.cancelAuthentication()
        await login.value
    }

    @Test func liveStoreInvalidatesRuntimeAfterCancelledLoginCompletesSuccessfully() async throws {
        let homeURL = try temporaryHome()
        let sharedAuthURL = homeURL
            .appendingPathComponent(".codex_review", isDirectory: true)
            .appendingPathComponent("auth.json")
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        try FileManager.default.createDirectory(
            at: sharedAuthURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8).write(to: sharedAuthURL)

        _ = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-cancelled", success: true)
        )

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
        #expect(FileManager.default.fileExists(atPath: sharedAuthURL.path) == false)
        #expect(await transport.recordedRequests().map(\.method).count { $0 == "account/read" } == 1)
    }

    @Test func liveStoreRuntimeCloseRollsBackUnresolvedCancelledLogin() async throws {
        let homeURL = try temporaryHome()
        let sharedAuthURL = homeURL
            .appendingPathComponent(".codex_review", isDirectory: true)
            .appendingPathComponent("auth.json")
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        try FileManager.default.createDirectory(
            at: sharedAuthURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{\"tokens\":{\"id_token\":\"late-cancelled\"}}".utf8).write(to: sharedAuthURL)

        await store.stop()

        #expect(FileManager.default.fileExists(atPath: sharedAuthURL.path) == false)
    }

    @Test func liveStoreRestoresPriorSharedAuthAfterCancelledLoginSucceeds() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let sharedAuthURL = codexHomeURL.appendingPathComponent("auth.json")
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        let priorAuth = try savedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        try priorAuth.write(to: sharedAuthURL)
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.signIn()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        try Data("{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8).write(to: sharedAuthURL)
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-cancelled", success: true)
        )

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(try Data(contentsOf: sharedAuthURL) == priorAuth)
        #expect(try activeAccountKey(homeURL: homeURL) == "active@example.com")
    }

    @Test func liveStoreKeepsCommittedLoginWhenCancellationInterruptsRateEnrichment() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let sharedAuthURL = codexHomeURL.appendingPathComponent("auth.json")
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "active@example.com")
        try savedAccountAuth(
            homeURL: homeURL,
            accountKey: "active@example.com"
        ).write(to: sharedAuthURL)
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport, accountEmail: "active@example.com")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled-after-commit",
                authURL: "https://auth.invalid/cancelled-after-commit",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "cancelled@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.signIn()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let committedAuth = Data(
            "{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8
        )
        try committedAuth.write(to: sharedAuthURL)
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-cancelled-after-commit",
                success: true
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        let rateLimitGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/rateLimits/read",
            gate: rateLimitGate
        )
        let accountUpdateReceipt = try await transport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await transport.waitForActiveRequests(method: "account/rateLimits/read")
        #expect(store.auth.isAuthenticating == false)
        #expect(store.auth.selectedAccount?.accountKey == "cancelled@example.com")
        #expect(store.auth.persistedActiveAccountKey == "cancelled@example.com")
        #expect(store.auth.persistedAccounts.contains {
            $0.accountKey == "cancelled@example.com"
        })
        #expect(store.auth.selectedAccount?.rateLimits.isEmpty == true)
        #expect(try activeAccountKey(homeURL: homeURL) == "cancelled@example.com")

        await store.cancelAuthentication()

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "cancelled@example.com")
        #expect(store.auth.persistedActiveAccountKey == "cancelled@example.com")
        #expect(store.auth.persistedAccounts.contains {
            $0.accountKey == "cancelled@example.com"
        })
        #expect(try Data(contentsOf: sharedAuthURL) == committedAuth)
        #expect(await transport.recordedRequests().map(\.method).count {
            $0 == "account/login/cancel"
        } == 0)
        await rateLimitGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(accountUpdateReceipt)
        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "cancelled@example.com")
        #expect(store.auth.selectedAccount?.rateLimits.isEmpty == true)
        #expect(try Data(contentsOf: sharedAuthURL) == committedAuth)
    }

    @Test func liveStoreLateCancelledLoginSuccessPreservesNewerAuthorizedAccount() async throws {
        let homeURL = try temporaryHome()
        let sharedAuthURL = homeURL
            .appendingPathComponent(".codex_review", isDirectory: true)
            .appendingPathComponent("auth.json")
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        for loginID in ["login-cancelled", "login-authorized"] {
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
                ),
                for: "account/login/start"
            )
        }
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "authorized@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let cancelledSession = await sessions.waitForSession()
        await cancelledSession.waitUntilWaitingForCallback()
        await store.cancelAuthentication()
        await store.addAccount()
        let authorizedSession = await sessions.waitForSession()
        await authorizedSession.waitUntilWaitingForCallback()
        #expect(authorizedSession !== cancelledSession)
        try FileManager.default.createDirectory(
            at: sharedAuthURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{\"tokens\":{\"id_token\":\"authorized\"}}".utf8).write(to: sharedAuthURL)
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-authorized", success: true)
        )
        try await transport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        #expect(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.accountKey == "authorized@example.com"
                && store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20
        })
        let authorizedAuth = try savedAccountAuth(
            homeURL: homeURL,
            accountKey: "authorized@example.com"
        )

        try Data("{\"tokens\":{\"id_token\":\"cancelled\"}}".utf8).write(to: sharedAuthURL)
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-cancelled", success: true)
        )

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(try Data(contentsOf: sharedAuthURL) == authorizedAuth)
        #expect(try activeAccountKey(homeURL: homeURL) == "authorized@example.com")
    }

    @Test func liveStoreInvalidatesRuntimeWhenCancelledAfterLoginCompletion() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-completed",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-completed", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)

        await store.cancelAuthentication()

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func liveStoreInvalidatesRuntimeWhenCancellationInterleavesWithLoginCompletion() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-completed",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let sessionCancellationGate = AsyncGate()
        session.holdCancellation(on: sessionCancellationGate)
        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-completed", success: true)
        )
        await waitUntil { session.isCancelled }

        await store.cancelAuthentication()
        await sessionCancellationGate.open()

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func liveStorePublishesLoginFailureBeforeSessionCancellationSuspends() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-failed",
                authURL: "https://auth.invalid/session-failure",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let sessionCancellationGate = AsyncGate()
        session.holdCancellation(on: sessionCancellationGate)
        let failureReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-failed",
                success: false,
                error: "Login failed during cleanup."
            )
        )
        await waitUntil { session.isCancelled }

        await store.cancelAuthentication()

        #expect(failedMessage(from: store.auth.phase) == "Login failed during cleanup.")
        await sessionCancellationGate.open()
        await store.waitForLiveAuthNotificationCompletionForTesting(failureReceipt)
        #expect(failedMessage(from: store.auth.phase) == "Login failed during cleanup.")
    }

    @Test func liveStoreInvalidatesRuntimeWhenSuccessArrivesDuringCancellationRequest() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let cancelGate = AsyncGate()
        await transport.holdNext(method: "account/login/cancel", gate: cancelGate)
        let cancellation = Task { @MainActor in await store.cancelAuthentication() }
        await transport.waitForActiveRequests(method: "account/login/cancel")

        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-cancelled", success: true)
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        await cancelGate.open()
        await cancellation.value

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.selectedAccount == nil)
    }

    @Test func liveStoreCancellationIgnoresExpectedFailureCompletion() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-cancelled",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        let cancelGate = AsyncGate()
        await transport.holdNext(method: "account/login/cancel", gate: cancelGate)
        let cancellation = Task { @MainActor in await store.cancelAuthentication() }
        await transport.waitForActiveRequests(method: "account/login/cancel")
        let completionReceipt = try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(
                loginID: "login-cancelled",
                success: false,
                error: "Login was not completed"
            )
        )
        await store.waitForLiveAuthNotificationCompletionForTesting(completionReceipt)
        await cancelGate.open()
        await cancellation.value

        #expect(store.auth.phase == .signedOut)
        #expect(store.serverState == .running)
    }

    @Test func liveStoreLateCancelledLoginSuccessRevokesReplacementCallbackCommit() async throws {
        let transport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(transport)
        for loginID in ["login-cancelled", "login-replacement"] {
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
                ),
                for: "account/login/start"
            )
            try await transport.enqueue(
                AppServerAPI.Account.Login.Cancel.Response(),
                for: "account/login/cancel"
            )
        }
        try await transport.enqueue(AppServerAPI.Account.Login.Complete.Response(), for: "account/login/complete")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "replacement@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let cancelledSession = await sessions.waitForSession()
        await cancelledSession.waitUntilWaitingForCallback()
        await store.cancelAuthentication()

        await store.addAccount()
        let replacementSession = await sessions.waitForSession()
        await replacementSession.waitUntilWaitingForCallback()
        #expect(replacementSession !== cancelledSession)
        let completionGate = AsyncGate()
        await transport.holdNextIgnoringCancellation(
            method: "account/login/complete",
            gate: completionGate
        )
        replacementSession.complete(
            with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=replacement")!
        )
        await transport.waitForActiveRequests(method: "account/login/complete")

        try await transport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-cancelled", success: true)
        )
        await completionGate.open()

        #expect(await waitUntil(timeout: .seconds(2)) {
            if case .failed = store.serverState { return true }
            return false
        })
        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "replacement@example.com" } == false)
    }

    @Test func liveStoreAddsAccountWithoutSwitchingExistingActiveAccount() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "active@example.com", planType: "pro")
            ),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")

        let authTransport = FakeJSONRPCTransport()
        try await authTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await authTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-2",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: nil
            ),
            for: "account/login/start"
        )
        try await authTransport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await authTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 25, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let refreshTransport = FakeJSONRPCTransport()
        let refreshGate = AsyncGate()
        await refreshTransport.hold(method: "account/rateLimits/read", gate: refreshGate)
        try await refreshTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await refreshTransport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "new@example.com", planType: "plus")
            ),
            for: "account/read"
        )
        try await refreshTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 44, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        var nonPrimaryTransports = [authTransport, refreshTransport]
        var nonPrimaryRuntimeIndex = 0
        var refreshCodexHomeURL: URL?
        let sessions = FakeWebAuthenticationSessions()
        let externalURLOpener = FakeExternalURLOpener()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            externalURLOpener: externalURLOpener.open,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                let runtimeIndex = nonPrimaryRuntimeIndex
                nonPrimaryRuntimeIndex += 1
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                if runtimeIndex == 0 {
                    try Data("{\"tokens\":{\"id_token\":\"login-token\"}}".utf8)
                        .write(to: codexHomeURL.appendingPathComponent("auth.json"))
                } else {
                    refreshCodexHomeURL = codexHomeURL
                }
                return nonPrimaryTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")

        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        await authTransport.waitForNotificationStreamCount(1)
        #expect(sessions.createdSessionCount == 1)
        #expect(externalURLOpener.openedURLs == [])
        let loginRequest = try #require(await authTransport.recordedRequests().first {
            $0.method == "account/login/start"
        })
        let loginParams = try #require(
            JSONSerialization.jsonObject(with: loginRequest.params) as? [String: Any]
        )
        let nativeWebAuthentication = try #require(
            loginParams["nativeWebAuthentication"] as? [String: Any]
        )
        #expect(nativeWebAuthentication["callbackUrlScheme"] as? String == "lynnpd.CodexReviewMonitor.auth")
        try await authTransport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        try await authTransport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-2", success: true)
        )
        try await authTransport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await authTransport.waitForRequestCount(4)
        await waitUntil {
            store.auth.persistedAccounts.contains { $0.accountKey == "new@example.com" }
                && store.auth.persistedAccounts.first { $0.accountKey == "new@example.com" }?.rateLimits.first?.usedPercent == 25
                && store.auth.isAuthenticating == false
        }

        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.persistedActiveAccountKey == "active@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey).contains("new@example.com"))
        #expect(store.auth.persistedAccounts.first { $0.accountKey == "new@example.com" }?.rateLimits.first?.usedPercent == 25)
        #expect(await mainTransport.recordedRequests().map(\.method).contains("account/login/start") == false)
        #expect(await authTransport.recordedRequests().map(\.method) == [
            "initialize",
            "account/login/start",
            "account/read",
            "account/rateLimits/read",
        ])

        async let refresh: Void = store.refreshAccountRateLimits(accountKey: "new@example.com")
        await refreshTransport.waitForRequestCount(3)
        let capturedRefreshCodexHomeURL = try #require(refreshCodexHomeURL)
        try Data("{\"tokens\":{\"id_token\":\"refreshed-token\"}}".utf8)
            .write(to: capturedRefreshCodexHomeURL.appendingPathComponent("auth.json"))
        await refreshGate.open()
        await refresh
        await waitUntil {
            store.auth.persistedAccounts.first { $0.accountKey == "new@example.com" }?.rateLimits.first?.usedPercent == 44
        }

        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.persistedAccounts.first { $0.accountKey == "new@example.com" }?.rateLimits.first?.usedPercent == 44)
        #expect(try savedAccountAuth(homeURL: homeURL, accountKey: "new@example.com") == Data("{\"tokens\":{\"id_token\":\"refreshed-token\"}}".utf8))
        #expect(await refreshTransport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
            "account/rateLimits/read",
        ])
    }

    @Test func liveStoreDoesNotApplySavedAccountRateLimitsFromDifferentAuth() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com", "new@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "new@example.com")

        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")

        let refreshTransport = FakeJSONRPCTransport()
        try await refreshTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await refreshTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await refreshTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 44, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )

        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                return refreshTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.refreshAccountRateLimits(accountKey: "new@example.com")
        let newAccount = store.auth.persistedAccounts.first { $0.accountKey == "new@example.com" }

        #expect(newAccount?.rateLimits.isEmpty == true)
        #expect(newAccount?.requiresReauthentication == true)
        #expect(newAccount?.lastRateLimitError?.contains("Saved authentication is for") == true)
        #expect(await refreshTransport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
        ])
    }

    @Test func liveStoreAddAccountActivatesNewLoginWhenPersistedAccountsHaveNoActiveAccount() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: nil,
            accounts: ["existing@example.com"]
        )
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-new",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await transport.enqueue(AppServerAPI.Account.Login.Complete.Response(), for: "account/login/complete")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "new@example.com", planType: "plus")),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 20, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return transport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        #expect(store.auth.selectedAccount == nil)
        #expect(store.auth.persistedAccounts.map(\.accountKey) == ["existing@example.com"])

        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        session.complete(with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=1")!)
        await waitUntil {
            store.auth.selectedAccount?.accountKey == "new@example.com"
                && store.auth.selectedAccount?.rateLimits.first?.usedPercent == 20
        }

        #expect(store.auth.persistedActiveAccountKey == "new@example.com")
        #expect(try activeAccountKey(homeURL: homeURL) == "new@example.com")
        #expect(store.auth.persistedAccounts.map(\.accountKey) == [
            "new@example.com",
            "existing@example.com",
        ])
        #expect(await transport.recordedRequests().map(\.method) == [
            "initialize",
            "account/read",
            "config/read",
            "model/list",
            "account/login/start",
            "account/login/complete",
            "account/read",
            "account/rateLimits/read",
        ])
    }

    @Test func liveStoreAddAccountSetupFailureRecordsAuthenticationFailure() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-2",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await loginTransport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: { _, _, _, _ in
                throw CodexReviewAPI.Error.io("Authentication presentation failed.")
            },
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        let previousFailureCount = store.auth.authenticationFailureCount
        await store.addAccount()
        await loginTransport.waitForRequestCount(3)

        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(store.auth.authenticationFailureCount == previousFailureCount + 1)
        #expect(failedMessage(from: store.auth.phase) == "Authentication presentation failed.")
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        await waitUntil {
            FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false
        }
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
        #expect(await loginTransport.recordedRequests().map(\.method) == [
            "initialize",
            "account/login/start",
            "account/login/cancel",
        ])
    }

    @Test func liveStoreIgnoresNonCodexRateLimitNotifications() async throws {
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300),
                planType: "pro"
            )),
            for: "account/rateLimits/read"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": try temporaryHome().path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await transport.waitForNotificationStreamCount(1)
        await waitUntil {
            store.auth.selectedAccount?.rateLimits.first?.usedPercent == 10
        }
        try await transport.emitServerNotification(
            method: "account/rateLimits/updated",
            params: TestRateLimitsUpdatedNotification(rateLimits: .init(
                limitID: "openai",
                primary: .init(usedPercent: 99, windowDurationMins: 300),
                planType: "other"
            ))
        )
        try await transport.emitServerNotification(
            method: "account/rateLimits/updated",
            params: TestRateLimitsUpdatedNotification(rateLimits: .init(
                limitID: "codex_bengalfox",
                primary: .init(usedPercent: 11, windowDurationMins: 300)
            ))
        )
        await waitUntil {
            store.auth.selectedAccount?.rateLimits.first?.usedPercent == 11
        }

        #expect(store.auth.selectedAccount?.planType == "pro")
        #expect(store.auth.selectedAccount?.rateLimits.map(\.usedPercent) == [11])
    }

    @Test func liveStoreSwitchingAccountRestartsRuntimeAndCancelsRunningReviews() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "first@example.com",
            accounts: ["first@example.com", "second@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "second@example.com")

        let firstTransport = FakeJSONRPCTransport()
        try await firstTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await firstTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "first@example.com", planType: "pro")),
            for: "account/read"
        )
        try await firstTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await firstTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Thread.Start.Response(threadID: "thread-first", model: "gpt-5"), for: "thread/start")
        try await firstTransport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-first"), for: "turn/start")
        try await firstTransport.enqueue(EmptyResponse(), for: "turn/interrupt")

        let secondTransport = FakeJSONRPCTransport()
        try await secondTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await secondTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "second@example.com", planType: "plus")),
            for: "account/read"
        )
        try await secondTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await secondTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await secondTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 30, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )

        var mainTransports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return mainTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        async let reviewRead = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-first"
        } != nil)

        let accountSwitch = Task { @MainActor in
            try await store.switchAccount(CodexAccount(email: "second@example.com"))
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            await firstTransport.recordedRequests().map(\.method).contains("turn/interrupt")
        })
        try await emitInterruptedTurn(
            firstTransport,
            threadID: "thread-first",
            turnID: "turn-first",
            message: "Account switched."
        )
        try await accountSwitch.value
        let result = try await reviewRead
        await secondTransport.waitForRequestCount(2)
        await firstTransport.waitForRequestCount(8)

        #expect(result.core.lifecycle.status == .cancelled)
        #expect(result.core.lifecycle.cancellation?.message == "Account switched.")
        #expect(store.auth.selectedAccount?.accountKey == "second@example.com")
        #expect(await firstTransport.recordedRequests().map(\.method).contains("turn/interrupt"))
        #expect(await secondTransport.recordedRequests().map(\.method).contains("account/read"))
    }

    @Test func accountSwitchDuringHeldLiveStartPublishesOnlyPostSwitchRuntime() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "first@example.com",
            accounts: ["first@example.com", "second@example.com"]
        )
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "first@example.com")
        try writeSavedAccountAuth(homeURL: homeURL, accountKey: "second@example.com")

        let firstTransport = FakeJSONRPCTransport()
        let secondTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(firstTransport, accountEmail: "first@example.com")
        try await enqueueRuntimeStartResponses(secondTransport, accountEmail: "second@example.com")
        let heldAuthRead = AsyncGate()
        await firstTransport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: heldAuthRead
        )
        var transports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return transports.removeFirst()
            }
        )

        let initialStart = Task { @MainActor in await store.start() }
        await firstTransport.waitForRequestCount(2)
        let accountSwitch = Task { @MainActor in
            try await store.switchAccount(CodexAccount(email: "second@example.com"))
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.auth.selectedAccount?.accountKey == "second@example.com"
        })

        await heldAuthRead.open()
        try await accountSwitch.value
        await initialStart.value

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "second@example.com")
        #expect(await firstTransport.isClosedForTesting())
        #expect(transports.isEmpty)
        await store.stop()
    }

    @Test func staleAccountNotificationCannotOverwriteReplacementRuntime() async throws {
        let homeURL = try temporaryHome()
        let firstTransport = FakeJSONRPCTransport()
        let secondTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(firstTransport, accountEmail: "first@example.com")
        try await enqueueRuntimeStartResponses(secondTransport, accountEmail: "second@example.com")
        var transports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { _ in transports.removeFirst() }
        )
        await store.start()
        await firstTransport.waitForNotificationStreamCount(1)

        try await firstTransport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: "stale@example.com", planType: "pro")
            ),
            for: "account/read"
        )
        let staleReadGate = AsyncGate()
        await firstTransport.holdNextIgnoringCancellation(
            method: "account/read",
            gate: staleReadGate
        )
        let requestCount = await firstTransport.recordedRequests().count
        try await firstTransport.emitServerNotification(
            method: "account/updated",
            params: EmptyResponse()
        )
        await firstTransport.waitForRequestCount(requestCount + 1)

        let generationBeforeRestart = store.runtimeLifecycleAdmissionGeneration
        let restart = Task { @MainActor in await store.restart() }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.runtimeLifecycleAdmissionGeneration > generationBeforeRestart
        })
        await staleReadGate.open()
        await restart.value

        #expect(store.serverState == .running)
        #expect(store.auth.selectedAccount?.accountKey == "second@example.com")
        #expect(store.auth.accounts.contains { $0.accountKey == "stale@example.com" } == false)
        await store.stop()
    }

    @Test func liveStoreSignOutRestartsRuntimeAndCancelsRunningReviews() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )

        let firstTransport = FakeJSONRPCTransport()
        try await firstTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await firstTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await firstTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await firstTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Thread.Start.Response(threadID: "thread-active", model: "gpt-5"), for: "thread/start")
        try await firstTransport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-active"), for: "turn/start")
        try await firstTransport.enqueue(EmptyResponse(), for: "turn/interrupt")
        try await firstTransport.enqueue(EmptyResponse(), for: "account/logout")

        let secondTransport = FakeJSONRPCTransport()
        try await secondTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await secondTransport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await secondTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await secondTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")

        var mainTransports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return mainTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        async let reviewRead = store.startReview(
            sessionID: "session-1",
            request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
        )
        try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-active"
        } != nil)

        let logout = Task { @MainActor in await store.logout() }
        try #require(await waitUntil(timeout: .seconds(2)) {
            await firstTransport.recordedRequests().map(\.method).contains("turn/interrupt")
        })
        try await emitInterruptedTurn(
            firstTransport,
            threadID: "thread-active",
            turnID: "turn-active",
            message: "Signed out."
        )
        await logout.value
        let result = try await reviewRead
        await secondTransport.waitForRequestCount(2)

        let firstMethods = await firstTransport.recordedRequests().map(\.method)
        let interruptIndex = try #require(firstMethods.firstIndex(of: "turn/interrupt"))
        let logoutIndex = try #require(firstMethods.firstIndex(of: "account/logout"))
        #expect(interruptIndex < logoutIndex)
        #expect(result.core.lifecycle.status == .cancelled)
        #expect(result.core.lifecycle.cancellation?.message == "Signed out.")
        #expect(store.auth.selectedAccount == nil)
        #expect(store.auth.persistedAccounts.isEmpty)
        #expect(await secondTransport.recordedRequests().map(\.method).contains("account/read"))
    }

    @Test func liveStoreSwitchAccountFailsWhenSavedAuthIsMissing() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let originalAuth = Data("{\"tokens\":{\"id_token\":\"first\"}}".utf8)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "first@example.com",
            accounts: ["first@example.com", "second@example.com"]
        )
        try FileManager.default.createDirectory(at: mainCodexHomeURL, withIntermediateDirectories: true)
        try originalAuth.write(to: mainCodexHomeURL.appendingPathComponent("auth.json"))

        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "first@example.com", planType: "pro")),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await #expect(throws: (any Error).self) {
            try await store.switchAccount(CodexAccount(email: "second@example.com"))
        }

        #expect(store.auth.selectedAccount?.accountKey == "first@example.com")
        #expect(try activeAccountKey(homeURL: homeURL) == "first@example.com")
        #expect(try Data(contentsOf: mainCodexHomeURL.appendingPathComponent("auth.json")) == originalAuth)
    }

    @Test func liveStoreStopInterruptsMCPReviewBeforeDroppingBackend() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let interruptGate = AsyncGate()
        let transport = FakeJSONRPCTransport()
        await transport.holdNext(method: "turn/interrupt", gate: interruptGate)
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"), for: "thread/start")
        try await transport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-1"), for: "turn/start")
        try await transport.enqueue(EmptyResponse(), for: "turn/interrupt")
        try await enqueueReviewCleanupResponses(transport)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { store, _ in
                CodexReviewMCPHTTPServer(
                    adapter: CodexReviewMCPServer(store: store),
                    configuration: .init(port: 0)
                )
            },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return transport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        let endpoint = try #require(store.serverURL)
        async let reviewRead = startMCPReview(endpoint: endpoint)
        try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-1"
        } != nil)

        let stopTask = Task { @MainActor in
            await store.stop()
        }
        let interruptStarted = await waitUntil(timeout: .seconds(2)) {
            await transport.recordedRequests().map(\.method).contains("turn/interrupt")
        }
        let methodsBeforeInterruptCompletes = await transport.recordedRequests().map(\.method)
        let jobBeforeInterruptCompletes = try #require(store.jobs.first)
        #expect(jobBeforeInterruptCompletes.cancellationRequested)
        #expect(jobBeforeInterruptCompletes.core.lifecycle.cancellation?.message == "Review runtime stopped.")
        await interruptGate.open()
        try await emitInterruptedTurn(
            transport,
            threadID: "thread-1",
            turnID: "turn-1",
            message: "Review runtime stopped."
        )
        await stopTask.value
        let result = try await reviewRead

        #expect(interruptStarted)
        #expect(methodsBeforeInterruptCompletes.contains("turn/interrupt"))
        #expect(methodsBeforeInterruptCompletes.contains("thread/backgroundTerminals/clean") == false)
        #expect(methodsBeforeInterruptCompletes.contains("thread/delete") == false)
        #expect(result == "cancelled")
        let methods = await transport.recordedRequests().map(\.method)
        let interruptIndex = try #require(methods.firstIndex(of: "turn/interrupt"))
        let cleanupIndex = try #require(methods.firstIndex(of: "thread/backgroundTerminals/clean"))
        let deleteIndex = try #require(methods.firstIndex(of: "thread/delete"))
        #expect(interruptIndex < cleanupIndex)
        #expect(interruptIndex < deleteIndex)
    }

    @Test func liveStoreStopBoundsStuckReviewCancellationCleanup() async throws {
        let homeURL = try temporaryHome()
        let interruptGate = AsyncGate()
        let transport = FakeJSONRPCTransport()
        await transport.holdNext(method: "turn/interrupt", gate: interruptGate)
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"), for: "thread/start")
        try await transport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-1"), for: "turn/start")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let reviewRead = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-1"
        } != nil)

        let startedAt = Date()
        await store.stop()
        let elapsed = Date().timeIntervalSince(startedAt)
        let resultBeforeRemoteCleanupUnblocked = try await waitForTaskValue(reviewRead, timeout: .seconds(1))
        await interruptGate.open()
        let result = try #require(resultBeforeRemoteCleanupUnblocked)

        #expect(elapsed < 1)
        #expect(result.core.lifecycle.status == .cancelled)
        #expect(await transport.recordedRequests().map(\.method).contains("turn/interrupt"))
    }

    @Test func liveStoreStopForceClosesBeforeCleanupAfterInterruptRejection() async throws {
        let homeURL = try temporaryHome()
        let cleanupGate = AsyncGate()
        let transport = FakeJSONRPCTransport()
        await transport.holdNextIgnoringCancellation(
            method: "thread/backgroundTerminals/clean",
            gate: cleanupGate
        )
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"),
            for: "thread/start"
        )
        try await transport.enqueue(
            AppServerAPI.Turn.Start.Response(turnID: "turn-1"),
            for: "turn/start"
        )
        await transport.enqueueFailure(
            .responseError(code: -32000, message: "Interrupt rejected."),
            for: "turn/interrupt"
        )
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .seconds(5),
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        try #require(await StoreSnapshotProbe(store: store).waitUntil { snapshot in
            snapshot.jobs.first?.activeRun?.turnID == "turn-1"
        } != nil)

        let stop = Task { @MainActor in
            await store.stop()
        }
        await transport.waitUntilClosedForTesting()
        let methodsAtBoundary = await transport.recordedRequests().map(\.method)
        let jobAtForcedCloseBoundary = try #require(store.jobs.first)
        let statusAtForcedCloseBoundary = jobAtForcedCloseBoundary.core.lifecycle.status
        let cancellationAtForcedCloseBoundary = jobAtForcedCloseBoundary.core.lifecycle.cancellation
        let cancellationWasPendingAtForcedCloseBoundary = jobAtForcedCloseBoundary.cancellationRequested
        await cleanupGate.open()
        await stop.value
        let result = try await review.value

        #expect(methodsAtBoundary.contains("thread/backgroundTerminals/clean") == false)
        #expect(methodsAtBoundary.contains("turn/interrupt"))
        #expect(statusAtForcedCloseBoundary != .failed)
        #expect(cancellationAtForcedCloseBoundary?.message == "Review runtime stopped.")
        #expect(cancellationWasPendingAtForcedCloseBoundary || statusAtForcedCloseBoundary == .cancelled)
        #expect(result.core.lifecycle.status == .cancelled && result.core.lifecycle.cancellation?.message == "Review runtime stopped.")
    }

    @Test func liveStoreStopDetachesStartingWorkerFromPreCancellationSnapshot() async throws {
        let homeURL = try temporaryHome()
        let reviewStartGate = AsyncGate()
        let transport = FakeJSONRPCTransport()
        await transport.holdNextIgnoringCancellation(method: "turn/start", gate: reviewStartGate)
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"),
            for: "thread/start"
        )
        try await transport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-1"), for: "turn/start")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .milliseconds(20),
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            await transport.recordedRequests().contains { $0.method == "turn/start" }
        })
        let job = try #require(store.jobs.first)
        guard case .starting = store.reviewAttemptOwnerships[job.id] else {
            Issue.record("Expected the held turn/start to retain its starting owner.")
            return
        }

        let stop = Task { @MainActor in
            await store.stop()
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.runtimeStopDetachedReviewWorkerTasks[job.id] != nil
        })
        let detachedWorker = try #require(
            store.runtimeStopDetachedReviewWorkerTasks[job.id]
        )
        let ownershipRemainedStarting: Bool
        if case .starting = store.reviewAttemptOwnerships[job.id] {
            ownershipRemainedStarting = true
        } else {
            ownershipRemainedStarting = false
        }

        #expect(store.reviewWorkerTasks[job.id] == nil)
        #expect(ownershipRemainedStarting)

        await stop.value
        let result = try #require(try await waitForTaskValue(review, timeout: .seconds(1)))
        await reviewStartGate.open()
        await detachedWorker.value

        #expect(result.core.lifecycle.status == .cancelled)
        #expect(store.reviewAttemptOwnerships[job.id] == nil)
        #expect(store.runtimeStopDetachedReviewWorkerTasks[job.id] == nil)
        #expect(await transport.isClosedForTesting())
    }

    @Test func liveStoreStopDrainsRecoveryWaitingWorkerCleanupBeforeDroppingBackend() async throws {
        let homeURL = try temporaryHome()
        let cleanupGate = AsyncGate()
        let networkMonitor = ManualCodexReviewNetworkMonitor()
        let transport = FakeJSONRPCTransport()
        await transport.holdNextIgnoringCancellation(
            method: "thread/backgroundTerminals/clean",
            gate: cleanupGate
        )
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"),
            for: "thread/start"
        )
        try await transport.enqueue(
            AppServerAPI.Turn.Start.Response(turnID: "turn-1"),
            for: "turn/start"
        )
        try await transport.enqueue(EmptyResponse(), for: "turn/interrupt")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            shutdownCleanupTimeout: .seconds(1),
            networkMonitor: networkMonitor,
            networkRecoveryPolicy: .init(sleep: { _ in }),
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        let reviewRead = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        try #require(await waitUntil(timeout: .seconds(2)) { store.jobs.first?.core.run.turnID == "turn-1" })

        networkMonitor.yield(.init(status: .unsatisfied))
        try #require(await waitUntil(timeout: .seconds(2)) {
            await transport.recordedRequests().map(\.method).contains("turn/interrupt")
        })
        try await emitInterruptedTurn(
            transport,
            threadID: "thread-1",
            turnID: "turn-1",
            message: "Network recovery"
        )
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.liveReviewRecoveryRouteCountForTesting == 1
        })

        let stopFinished = CompletionFlag()
        let stopTask = Task { @MainActor in
            await store.stop()
            await stopFinished.complete()
        }
        let cleanupStarted = await waitUntil(timeout: .seconds(2)) {
            await transport.recordedRequests().map(\.method).contains("thread/backgroundTerminals/clean")
        }
        let stoppedBeforeCleanupUnblocked = await waitUntil(timeout: .milliseconds(100)) {
            await stopFinished.isCompleted()
        }
        await cleanupGate.open()
        await stopTask.value
        let result = try await reviewRead.value

        #expect(cleanupStarted)
        #expect(stoppedBeforeCleanupUnblocked == false)
        #expect(result.core.lifecycle.status == .cancelled)
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods.contains("thread/delete"))
        #expect(store.liveReviewRecoveryRouteCountForTesting == 0)
    }

    @Test func liveStoreMarksRuntimeFailedWhenAppServerNotificationStreamCloses() async throws {
        let homeURL = try temporaryHome()
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )

        await store.start(forceRestartIfNeeded: true)
        await transport.waitForNotificationStreamCount(1)
        await transport.finishNotificationStreams(throwing: JSONRPC.Error.closed)
        await waitUntil {
            if case .failed = store.serverState {
                return true
            }
            return false
        }

        guard case .failed(let message) = store.serverState else {
            Issue.record("Expected failed server state.")
            return
        }
        #expect(message.contains("JSON-RPC transport is closed"))
        #expect(store.serverURL == nil)
    }

    @Test func notificationFailurePublishesBeforeHeldTeardownAndExplicitStopCancelsWaitingStart() async throws {
        let homeURL = try temporaryHome()
        let stopGate = AsyncGate()
        let firstTransport = FakeJSONRPCTransport()
        let secondTransport = FakeJSONRPCTransport()
        for transport in [firstTransport, secondTransport] {
            try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
            try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
            try await transport.enqueue(
                AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
                for: "config/read"
            )
            try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        }
        let firstServer = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19435/mcp")),
            stopGate: stopGate
        )
        let secondServer = ControlledMCPHTTPServer(
            endpoint: try #require(URL(string: "http://127.0.0.1:19436/mcp"))
        )
        var transports = [firstTransport, secondTransport]
        var servers = [firstServer, secondServer]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            mcpHTTPServerFactory: { _, _ in servers.removeFirst() },
            mcpHTTPServerBindChecker: { _ in },
            transportFactory: { _ in transports.removeFirst() }
        )

        await store.start()
        await firstTransport.waitForNotificationStreamCount(1)
        await firstTransport.finishNotificationStreams(throwing: JSONRPC.Error.closed)
        try #require(await waitUntil(timeout: .seconds(2)) {
            firstServer.stopCallCount == 1
        })

        let expected = "Review runtime stopped unexpectedly: \(JSONRPC.Error.closed.localizedDescription)"
        #expect(store.serverState == .failed(expected))
        #expect(store.serverURL == nil)

        let generationBeforeStart = store.runtimeLifecycleAdmissionGeneration
        let pendingStart = Task { @MainActor in
            await store.start()
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.runtimeLifecycleAdmissionGeneration > generationBeforeStart
        })
        let waitingStartGeneration = store.runtimeLifecycleAdmissionGeneration
        let explicitStop = Task { @MainActor in
            await store.stop()
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.runtimeLifecycleAdmissionGeneration > waitingStartGeneration
                && store.runtimeTeardownFinalState == .stopped
        })
        #expect(store.serverState == .failed(expected))

        await stopGate.open()
        await explicitStop.value
        await pendingStart.value

        #expect(store.serverState == .stopped)
        #expect(store.serverURL == nil)
        #expect(firstServer.stopCallCount == 1)
        #expect(secondServer.startCallCount == 0)
        #expect(servers.count == 1)
        #expect(transports.count == 1)
    }

    @Test func explicitStopJoinsLiveRuntimeFailureWithoutRewritingCleanupReason() async throws {
        let homeURL = try temporaryHome()
        let interruptGate = AsyncGate()
        let transport = FakeJSONRPCTransport()
        await transport.holdNext(method: "turn/interrupt", gate: interruptGate)
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await transport.enqueue(
            AppServerAPI.Thread.Start.Response(threadID: "thread-1", model: "gpt-5"),
            for: "thread/start"
        )
        try await transport.enqueue(AppServerAPI.Turn.Start.Response(turnID: "turn-1"), for: "turn/start")
        try await transport.enqueue(EmptyResponse(), for: "turn/interrupt")
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: transport
        )
        await store.start(forceRestartIfNeeded: true)
        let review = Task { @MainActor in
            try await store.startReview(
                sessionID: "session-1",
                request: .init(cwd: "/tmp/project", target: .uncommittedChanges)
            )
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.jobs.first?.core.run.turnID == "turn-1"
        })

        let failure = Task { @MainActor in
            await store.stop(intent: .unexpectedFailure("Injected live failure."))
        }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.jobs.first?.cancellationRequested == true
        })
        let expected = "Review runtime stopped unexpectedly: Injected live failure."
        #expect(store.jobs.first?.core.lifecycle.cancellation?.message == expected)
        let explicitStop = Task { @MainActor in await store.stop() }
        try #require(await waitUntil(timeout: .seconds(2)) {
            store.runtimeTeardownFinalState == .stopped
        })
        #expect(await transport.recordedRequests().map(\.method).filter { $0 == "turn/interrupt" }.count == 1)

        await interruptGate.open()
        try await emitInterruptedTurn(
            transport,
            threadID: "thread-1",
            turnID: "turn-1",
            message: expected
        )
        await failure.value
        await explicitStop.value
        let result = try await review.value
        #expect(result.core.lifecycle.cancellation?.message == expected)
        #expect(store.serverState == .stopped)
        let methods = await transport.recordedRequests().map(\.method)
        #expect(methods.filter { $0 == "turn/interrupt" }.count == 1)
        #expect(methods.filter { $0 == "thread/delete" }.count == 1)
    }

    @Test func stoppingDuringExecutableResolutionDoesNotLaunchARuntime() async throws {
        let homeURL = try temporaryHome()
        let resolutionEntered = DispatchSemaphore(value: 0)
        let releaseResolution = DispatchSemaphore(value: 0)
        defer { releaseResolution.signal() }
        let resolver = CodexExecutableResolver(configuration: .init(
            homeDirectory: homeURL,
            fallbackBinDirectories: [],
            fileSystem: .init(
                canonicalURL: { url in
                    resolutionEntered.signal()
                    releaseResolution.wait()
                    return url
                },
                isExecutableRegularFile: { _ in true }
            )
        ))
        var transportFactoryCalls = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(codexExecutablePath: homeURL.appendingPathComponent("codex").path),
            codexExecutableResolver: resolver,
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            resolvedTransportFactory: { _, _ in
                transportFactoryCalls += 1
                return FakeJSONRPCTransport()
            }
        )
        let start = Task { await store.start() }
        let hasEnteredResolution: @Sendable () -> Bool = {
            resolutionEntered.wait(timeout: .now()) == .success
        }
        try #require(await waitUntil(timeout: .seconds(2)) { hasEnteredResolution() })
        guard case .acquiring(_, _, let acquisition) = store.runtimeState else {
            Issue.record("Expected a runtime acquisition during executable resolution.")
            return
        }
        let stop = Task { await store.stop() }
        try #require(await waitUntil(timeout: .seconds(2)) { acquisition.isCancelled })
        releaseResolution.signal()
        await start.value
        await stop.value

        #expect(transportFactoryCalls == 0)
        #expect(store.serverState == .stopped)
        await store.shutdown()
    }

    @Test func liveStoreResolvesExecutablesOffTheMainThread() async throws {
        let homeURL = try temporaryHome()
        let resolver = CodexExecutableResolver(configuration: .init(
            homeDirectory: homeURL,
            fallbackBinDirectories: [],
            fileSystem: .init(
                canonicalURL: { url in
                    #expect(Thread.isMainThread == false)
                    return url
                },
                isExecutableRegularFile: { _ in
                    #expect(Thread.isMainThread == false)
                    return false
                }
            )
        ))
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            codexExecutableResolver: resolver,
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            resolvedTransportFactory: { _, _ in
                Issue.record("No transport should be created for a missing executable.")
                return FakeJSONRPCTransport()
            }
        )
        await store.start()
        guard case .failed = store.serverState else {
            Issue.record("Expected a missing executable to fail runtime preparation.")
            await store.shutdown()
            return
        }
        await store.shutdown()
    }

    @Test func liveStoreReplaysExecutableResolutionFailureWithoutTransportSearch() async throws {
        let homeURL = try temporaryHome()
        var transportFactoryCalls = 0
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            codexExecutableResolver: makeResolver(),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            resolvedTransportFactory: { _, _ in
                transportFactoryCalls += 1
                return FakeJSONRPCTransport()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        let firstFailure = store.serverState
        await store.start(forceRestartIfNeeded: true)

        #expect(store.serverState == firstFailure)
        #expect(transportFactoryCalls == 0)
        guard case .failed(let message) = firstFailure else {
            Issue.record("Expected executable resolution failure.")
            return
        }
        #expect(message.contains("No usable Codex executable was found."))
    }

    @Test func liveStoreCanRetrySetupAfterInstallingCodex() async throws {
        let homeURL = try temporaryHome()
        let executableURL = homeURL.appendingPathComponent("codex")
        let transport = FakeJSONRPCTransport()
        try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(requiresOpenAIAuth: true), for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")), for: "config/read"
        )
        try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let resolver = CodexExecutableResolver(configuration: .init(
            homeDirectory: homeURL, fallbackBinDirectories: [], fileSystem: .live
        ))
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path, "PATH": homeURL.path],
            codexExecutableResolver: resolver,
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            resolvedTransportFactory: { _, selectedExecutable in
                #expect(selectedExecutable == executableURL.resolvingSymlinksInPath())
                return transport
            }
        )
        await store.start()
        guard case .failed = store.serverState else {
            Issue.record("Missing Codex should fail setup.")
            return
        }
        #expect(store.serverStatus.executableFailure == .notFound)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executableURL.path)

        await store.restart()

        #expect(store.serverState == .running)
        #expect(store.serverStatus.executableFailure == nil)
        #expect(store.canPerformPrimaryAuthenticationAction)
        #expect(store.auth.accounts.isEmpty)
        await store.stop()
    }

    @Test func liveStoreResolvesUpdatedExecutableForStagingAndCleansLoginOnFailure() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-1",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        let sessions = FakeWebAuthenticationSessions()
        var isolatedCodexHomeURL: URL?
        let executableURL = homeURL.appendingPathComponent("codex-v1")
        let updatedExecutableURL = homeURL.appendingPathComponent("codex-v2")
        let launcherURL = homeURL.appendingPathComponent("codex")
        for url in [executableURL, updatedExecutableURL] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try FileManager.default.createSymbolicLink(at: launcherURL, withDestinationURL: executableURL)
        let resolver = CodexExecutableResolver(configuration: .init(
            homeDirectory: homeURL,
            fallbackBinDirectories: [],
            fileSystem: .live
        ))
        var runtimeExecutables: [URL] = []
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            runtimePreferences: .init(codexExecutablePath: launcherURL.path),
            codexExecutableResolver: resolver,
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            resolvedTransportFactory: { codexHomeURL, resolvedExecutableURL in
                runtimeExecutables.append(resolvedExecutableURL)
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await mainTransport.waitForNotificationStreamCount(1)
        try FileManager.default.removeItem(at: launcherURL)
        try FileManager.default.createSymbolicLink(at: launcherURL, withDestinationURL: updatedExecutableURL)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        #expect(runtimeExecutables.map(\.path) == [executableURL, updatedExecutableURL].map {
            $0.resolvingSymlinksInPath().path
        })
        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path))

        await mainTransport.finishNotificationStreams(throwing: JSONRPC.Error.closed)
        await waitUntil {
            if case .failed = store.serverState {
                return true
            }
            return false
        }
        await waitUntil {
            await loginTransport.isClosedForTesting()
        }

        #expect(await loginTransport.isClosedForTesting())
        await waitUntil {
            FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false
        }
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
        await #expect(throws: JSONRPC.Error.closed) {
            _ = try await loginTransport.send(JSONRPC.Request(id: 99, method: "ping", params: Data()))
        }
    }

    @Test func liveStoreRemovingActiveAccountClearsSharedAuthAndRestartsSignedOutRuntime() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        try Data("{\"tokens\":{\"id_token\":\"test\"}}".utf8)
            .write(to: mainCodexHomeURL.appendingPathComponent("auth.json"))

        let firstTransport = FakeJSONRPCTransport()
        try await firstTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await firstTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await firstTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await firstTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        try await firstTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        try await firstTransport.enqueue(EmptyResponse(), for: "account/logout")

        let secondTransport = FakeJSONRPCTransport()
        try await secondTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await secondTransport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
        try await secondTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await secondTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")

        var mainTransports = [firstTransport, secondTransport]
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                #expect(codexHomeURL == mainCodexHomeURL)
                return mainTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        try await store.removeAccount(accountKey: "active@example.com")
        await secondTransport.waitForRequestCount(2)

        #expect(FileManager.default.fileExists(atPath: mainCodexHomeURL.appendingPathComponent("auth.json").path) == false)
        #expect(store.auth.selectedAccount == nil)
        #expect(store.auth.persistedAccounts.isEmpty)
        #expect(await firstTransport.recordedRequests().map(\.method).contains("account/logout"))
        #expect(await secondTransport.recordedRequests().map(\.method).contains("account/read"))
    }

    @Test func liveStoreClosesIsolatedLoginRuntimeWhenMainRuntimeIsUnavailable() async throws {
        let homeURL = try temporaryHome()
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return FakeJSONRPCTransport()
            }
        )

        await store.addAccount()

        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(failedMessage(from: store.auth.phase) == "Review runtime is not running.")
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
    }

    @Test func liveStoreClosesIsolatedLoginRuntimeWhenLoginStartFails() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        await loginTransport.enqueueFailure(
            .responseError(code: -32603, message: "login unavailable"),
            for: "account/login/start"
        )
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()

        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        #expect(failedMessage(from: store.auth.phase) == "login unavailable")
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
    }

    @Test func liveStoreRuntimeStopJoinsHeldAuthenticationFactory() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(homeURL: homeURL, activeAccountKey: "active@example.com", accounts: ["active@example.com"])
        let firstMainTransport = FakeJSONRPCTransport()
        let secondMainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(firstMainTransport, accountEmail: "active@example.com")
        try await enqueueRuntimeStartResponses(secondMainTransport, accountEmail: "active@example.com")
        let firstLoginTransport = FakeJSONRPCTransport()
        let secondLoginTransport = FakeJSONRPCTransport()
        try await secondLoginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await secondLoginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-after-stop",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await secondLoginTransport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        var mainTransports = [firstMainTransport, secondMainTransport]
        var loginTransports = [firstLoginTransport, secondLoginTransport]
        var isolatedHomeURLs: [URL] = []
        let factoryEntered = AsyncGate()
        let factoryGate = AsyncGate()
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL { return mainTransports.removeFirst() }
                isolatedHomeURLs.append(codexHomeURL)
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                let transport = loginTransports.removeFirst()
                if isolatedHomeURLs.count == 1 {
                    await factoryEntered.open()
                    await factoryGate.waitIgnoringCancellation()
                }
                return transport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        async let firstStart: Void = store.addAccount()
        await factoryEntered.wait()
        async let joinedStart: Void = store.addAccount()
        let stop = Task { @MainActor in await store.stop() }
        await factoryGate.open()
        await firstStart
        await joinedStart
        await stop.value

        #expect(await firstLoginTransport.isClosedForTesting())
        #expect(await firstLoginTransport.recordedRequests().isEmpty)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[0].path) == false)
        #expect(isolatedHomeURLs.count == 1)

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        #expect(isolatedHomeURLs.count == 2)
        #expect(store.auth.isAuthenticating)
        await store.cancelAuthentication()
    }

    @Test func liveStoreLoginStartFailureCleansItsPendingResourcesNotReplacement() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(mainTransport, accountEmail: "active@example.com")
        let firstLoginTransport = FakeJSONRPCTransport()
        try await firstLoginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        await firstLoginTransport.enqueueFailure(
            .responseError(code: -32603, message: "first login unavailable"),
            for: "account/login/start"
        )
        let firstStartGate = AsyncGate()
        await firstLoginTransport.holdNextIgnoringCancellation(method: "account/login/start", gate: firstStartGate)
        let secondLoginTransport = FakeJSONRPCTransport()
        try await secondLoginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await secondLoginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-b",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        try await secondLoginTransport.enqueue(
            AppServerAPI.Account.Login.Cancel.Response(),
            for: "account/login/cancel"
        )
        let laterFailingTransport = FakeJSONRPCTransport()
        try await laterFailingTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        await laterFailingTransport.enqueueFailure(
            .responseError(code: -32603, message: "later login unavailable"),
            for: "account/login/start"
        )
        var loginTransports = [firstLoginTransport, secondLoginTransport, laterFailingTransport]
        var isolatedHomeURLs: [URL] = []
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedHomeURLs.append(codexHomeURL)
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        async let firstStart: Void = store.addAccount()
        await firstLoginTransport.waitForActiveRequests(method: "account/login/start")
        async let joinedStart: Void = store.addAccount()
        let failureCountBeforeFirstResult = store.auth.authenticationFailureCount
        let cancellation = Task { @MainActor in await store.cancelAuthentication() }

        await firstStartGate.open()
        await firstStart
        await joinedStart
        await cancellation.value

        #expect(await firstLoginTransport.isClosedForTesting())
        #expect(await secondLoginTransport.isClosedForTesting() == false)
        #expect(store.auth.authenticationFailureCount == failureCountBeforeFirstResult)
        #expect(store.auth.isAuthenticating == false)
        #expect(isolatedHomeURLs.count == 1)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[0].path) == false)

        await store.addAccount()
        let secondSession = await sessions.waitForSession()
        await secondSession.waitUntilWaitingForCallback()
        #expect(await secondLoginTransport.isClosedForTesting() == false)
        #expect(secondSession.isCancelled == false)
        #expect(store.auth.isAuthenticating)
        #expect(store.auth.authenticationFailureCount == failureCountBeforeFirstResult)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[1].path))

        await store.cancelAuthentication()
    }

    @Test func liveStoreLateNativeSessionCleansItsAdmittedScopeNotReplacement() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(mainTransport, accountEmail: "active@example.com")
        let firstLoginTransport = FakeJSONRPCTransport()
        let secondLoginTransport = FakeJSONRPCTransport()
        for (transport, loginID) in [(firstLoginTransport, "login-a"), (secondLoginTransport, "login-b")] {
            try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
                ),
                for: "account/login/start"
            )
            try await transport.enqueue(
                AppServerAPI.Account.Login.Cancel.Response(),
                for: "account/login/cancel"
            )
        }
        var loginTransports = [firstLoginTransport, secondLoginTransport]
        var isolatedHomeURLs: [URL] = []
        var sessions: [FakeWebAuthenticationSession] = []
        let firstFactoryStarted = AsyncGate()
        let firstFactoryGate = AsyncGate()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: { _, _, _, _ in
                let session = FakeWebAuthenticationSession()
                sessions.append(session)
                if sessions.count == 1 {
                    await firstFactoryStarted.open()
                    await firstFactoryGate.waitIgnoringCancellation()
                }
                return session
            },
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedHomeURLs.append(codexHomeURL)
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        async let firstStart: Void = store.addAccount()
        await firstFactoryStarted.wait()
        async let joinedStart: Void = store.addAccount()
        let failureCount = store.auth.authenticationFailureCount
        let cancellation = Task { @MainActor in await store.cancelAuthentication() }

        await firstFactoryGate.open()
        await firstStart
        await joinedStart
        await cancellation.value

        #expect(sessions[0].isCancelled)
        #expect(await firstLoginTransport.isClosedForTesting())
        #expect(await firstLoginTransport.recordedRequests().map(\.method).count { $0 == "account/login/cancel" } == 1)
        #expect(isolatedHomeURLs.count == 1)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[0].path) == false)
        #expect(store.auth.isAuthenticating == false)
        #expect(store.auth.authenticationFailureCount == failureCount)

        await store.addAccount()
        let replacementSession = sessions[1]
        await replacementSession.waitUntilWaitingForCallback()
        #expect(replacementSession.isCancelled == false)
        #expect(await secondLoginTransport.isClosedForTesting() == false)
        #expect(await secondLoginTransport.recordedRequests().map(\.method).contains("account/login/cancel") == false)
        #expect(store.auth.isAuthenticating)
        #expect(store.auth.authenticationFailureCount == failureCount)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[1].path))

        await store.cancelAuthentication()
        #expect(replacementSession.isCancelled)
        #expect(await secondLoginTransport.isClosedForTesting())
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[1].path) == false)
        #expect(await secondLoginTransport.recordedRequests().map(\.method).count { $0 == "account/login/cancel" } == 1)
        #expect(store.auth.selectedAccount?.accountKey == "active@example.com")
        #expect(store.auth.authenticationFailureCount == failureCount)
    }

    @Test func liveStoreCallbackSchemeMismatchCleansItsAdmittedScopeNotReplacement() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(mainTransport, accountEmail: "active@example.com")
        let displacedTransport = FakeJSONRPCTransport()
        let staleTransport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        let rateLimitTransport = FakeJSONRPCTransport()
        let finalTransport = FakeJSONRPCTransport()
        let loginFixtures = [
            (displacedTransport, "login-displaced", "lynnpd.CodexReviewMonitor.auth"),
            (staleTransport, "login-stale", "mismatched.callback.scheme"),
            (replacementTransport, "login-replacement", "lynnpd.CodexReviewMonitor.auth"),
            (rateLimitTransport, "login-rate-limit", "lynnpd.CodexReviewMonitor.auth"),
            (finalTransport, "login-final", "lynnpd.CodexReviewMonitor.auth"),
        ]
        for (transport, loginID, callbackScheme) in loginFixtures {
            try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: callbackScheme)
                ),
                for: "account/login/start"
            )
            try await transport.enqueue(
                AppServerAPI.Account.Login.Cancel.Response(),
                for: "account/login/cancel"
            )
        }
        try await replacementTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "stale-read@example.com", planType: "plus")),
            for: "account/read"
        )
        try await rateLimitTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "stale-rate@example.com", planType: "plus")),
            for: "account/read"
        )
        try await rateLimitTransport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 88, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
        let displacedCleanupGate = AsyncGate()
        await displacedTransport.hold(method: "account/login/cancel", gate: displacedCleanupGate)
        var loginTransports = [
            displacedTransport,
            staleTransport,
            replacementTransport,
            rateLimitTransport,
            finalTransport,
        ]
        var isolatedHomeURLs: [URL] = []
        var sessions: [FakeWebAuthenticationSession] = []
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: { _, _, _, _ in
                let session = FakeWebAuthenticationSession()
                sessions.append(session)
                return session
            },
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedHomeURLs.append(codexHomeURL)
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let displacedSession = sessions[0]
        await displacedSession.waitUntilWaitingForCallback()

        let displacedCancellation = Task { @MainActor in await store.cancelAuthentication() }
        await displacedTransport.waitForActiveRequests(method: "account/login/cancel")
        async let joinedStart: Void = store.addAccount()
        await displacedCleanupGate.open()
        await displacedCancellation.value
        await joinedStart
        #expect(displacedSession.isCancelled)
        #expect(await displacedTransport.isClosedForTesting())
        #expect(isolatedHomeURLs.count == 1)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[0].path) == false)

        let failureCountBeforeMismatch = store.auth.authenticationFailureCount
        await store.addAccount()
        #expect(await staleTransport.isClosedForTesting())
        #expect(store.auth.authenticationFailureCount == failureCountBeforeMismatch + 1)

        await store.addAccount()
        let replacementSession = sessions[1]
        await replacementSession.waitUntilWaitingForCallback()
        #expect(await replacementTransport.isClosedForTesting() == false)
        #expect(replacementSession.isCancelled == false)
        let failureCount = store.auth.authenticationFailureCount
        #expect(store.auth.isAuthenticating)
        #expect(isolatedHomeURLs.count == 3)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[1].path) == false)
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[2].path))
        #expect(await replacementTransport.isClosedForTesting() == false)
        #expect(await replacementTransport.recordedRequests().map(\.method).contains("account/login/cancel") == false)
        #expect(replacementSession.isCancelled == false)
        #expect(store.auth.isAuthenticating)
        #expect(store.auth.authenticationFailureCount == failureCount)

        let staleReadGate = AsyncGate()
        await replacementTransport.holdNext(method: "account/read", gate: staleReadGate)
        try await replacementTransport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-replacement", success: true)
        )
        try await replacementTransport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await replacementTransport.waitForActiveRequests(method: "account/read")
        await store.cancelAuthentication()
        await store.addAccount()
        let rateLimitSession = sessions[2]
        await rateLimitSession.waitUntilWaitingForCallback()
        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "stale-read@example.com" } == false)
        #expect(store.auth.authenticationFailureCount == failureCount)

        let staleRateLimitGate = AsyncGate()
        await rateLimitTransport.holdNext(method: "account/rateLimits/read", gate: staleRateLimitGate)
        try await rateLimitTransport.emitServerNotification(
            method: "account/login/completed",
            params: TestLoginCompletedNotification(loginID: "login-rate-limit", success: true)
        )
        try await rateLimitTransport.emitServerNotification(method: "account/updated", params: EmptyResponse())
        await rateLimitTransport.waitForActiveRequests(method: "account/rateLimits/read")
        await store.cancelAuthentication()
        await store.addAccount()
        let finalSession = sessions[3]
        await finalSession.waitUntilWaitingForCallback()
        let committedBeforeRateEnrichment = try #require(
            store.auth.persistedAccounts.first {
                $0.accountKey == "stale-rate@example.com"
            }
        )
        #expect(committedBeforeRateEnrichment.rateLimits.isEmpty)
        #expect(store.auth.authenticationFailureCount == failureCount)
        #expect(store.auth.isAuthenticating)

        await store.cancelAuthentication()
        #expect(await finalTransport.isClosedForTesting())
        #expect(FileManager.default.fileExists(atPath: isolatedHomeURLs[4].path) == false)
    }

    @Test func liveStoreStaleNativeCompletionCannotCommitAfterReplacement() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(homeURL: homeURL, activeAccountKey: "active@example.com", accounts: ["active@example.com"])
        let mainTransport = FakeJSONRPCTransport()
        try await enqueueRuntimeStartResponses(mainTransport, accountEmail: "active@example.com")
        let staleTransport = FakeJSONRPCTransport()
        let replacementTransport = FakeJSONRPCTransport()
        for (transport, loginID) in [(staleTransport, "login-stale-native"), (replacementTransport, "login-current")] {
            try await transport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
            try await transport.enqueue(
                AppServerAPI.Account.Login.Response.chatgpt(
                    loginID: loginID,
                    authURL: "https://example.com/auth",
                    nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
                ),
                for: "account/login/start"
            )
            try await transport.enqueue(AppServerAPI.Account.Login.Cancel.Response(), for: "account/login/cancel")
        }
        try await staleTransport.enqueue(AppServerAPI.Account.Login.Complete.Response(), for: "account/login/complete")
        try await staleTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "stale-native@example.com", planType: "plus")),
            for: "account/read"
        )
        let completeGate = AsyncGate()
        let readGate = AsyncGate()
        let cancelGate = AsyncGate()
        await staleTransport.holdNextIgnoringCancellation(method: "account/login/complete", gate: completeGate)
        await staleTransport.holdNextIgnoringCancellation(method: "account/read", gate: readGate)
        await staleTransport.holdNext(method: "account/login/cancel", gate: cancelGate)
        var loginTransports = [staleTransport, replacementTransport]
        let sessions = FakeWebAuthenticationSessions()
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL { return mainTransport }
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransports.removeFirst()
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let staleSession = await sessions.waitForSession()
        await staleSession.waitUntilWaitingForCallback()
        staleSession.complete(with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=stale")!)
        await staleTransport.waitForActiveRequests(method: "account/login/complete")
        let cancellation = Task { @MainActor in await store.cancelAuthentication() }
        await staleTransport.waitForActiveRequests(method: "account/login/cancel")
        async let joinedStart: Void = store.addAccount()
        await completeGate.open()
        await staleTransport.waitForActiveRequests(method: "account/read")
        await readGate.open()
        #expect(await waitUntil(timeout: .milliseconds(100)) {
            store.auth.persistedAccounts.contains { $0.accountKey == "stale-native@example.com" }
        } == false)
        await cancelGate.open()
        await cancellation.value
        await joinedStart
        await store.addAccount()
        let replacementSession = await sessions.waitForSession()
        await replacementSession.waitUntilWaitingForCallback()

        #expect(store.auth.persistedAccounts.contains { $0.accountKey == "stale-native@example.com" } == false)
        #expect(store.auth.isAuthenticating)
        #expect(replacementSession.isCancelled == false)
        await store.cancelAuthentication()
    }

    @Test func liveStoreClosesIsolatedLoginRuntimeWhenLoginCompletionFails() async throws {
        let homeURL = try temporaryHome()
        let mainCodexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        try writeRegistry(
            homeURL: homeURL,
            activeAccountKey: "active@example.com",
            accounts: ["active@example.com"]
        )
        let mainTransport = FakeJSONRPCTransport()
        try await mainTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await mainTransport.enqueue(
            AppServerAPI.Account.Read.Response(account: .chatGPT(email: "active@example.com", planType: "pro")),
            for: "account/read"
        )
        try await mainTransport.enqueue(
            AppServerAPI.Config.Read.Response(config: .init(model: "gpt-5")),
            for: "config/read"
        )
        try await mainTransport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
        let loginTransport = FakeJSONRPCTransport()
        try await loginTransport.enqueue(AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"), for: "initialize")
        try await loginTransport.enqueue(
            AppServerAPI.Account.Login.Response.chatgpt(
                loginID: "login-2",
                authURL: "https://example.com/auth",
                nativeWebAuthentication: .init(callbackURLScheme: "lynnpd.CodexReviewMonitor.auth")
            ),
            for: "account/login/start"
        )
        await loginTransport.enqueueFailure(
            .responseError(code: -32603, message: "login completion failed"),
            for: "account/login/complete"
        )
        let sessions = FakeWebAuthenticationSessions()
        var isolatedCodexHomeURL: URL?
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            nativeAuthenticationConfiguration: .init(
                callbackScheme: "lynnpd.CodexReviewMonitor.auth",
                browserSessionPolicy: .ephemeral,
                presentationAnchorProvider: { NSWindow() }
            ),
            webAuthenticationSessionFactory: sessions.makeSession,
            transportFactory: { codexHomeURL in
                if codexHomeURL == mainCodexHomeURL {
                    return mainTransport
                }
                isolatedCodexHomeURL = codexHomeURL
                try FileManager.default.createDirectory(at: codexHomeURL, withIntermediateDirectories: true)
                return loginTransport
            }
        )

        await store.start(forceRestartIfNeeded: true)
        await store.addAccount()
        let session = await sessions.waitForSession()
        await session.waitUntilWaitingForCallback()
        session.complete(with: URL(string: "lynnpd.CodexReviewMonitor.auth://callback?code=1")!)
        await loginTransport.waitForRequestCount(3)

        let resolvedIsolatedCodexHomeURL = try #require(isolatedCodexHomeURL)
        await waitUntil { failedMessage(from: store.auth.phase) == "login completion failed" }
        #expect(FileManager.default.fileExists(atPath: resolvedIsolatedCodexHomeURL.path) == false)
        #expect(await loginTransport.recordedRequests().map(\.method) == [
            "initialize",
            "account/login/start",
            "account/login/complete",
        ])
    }

    @Test func liveStoreRemovesOnlyEncodedSavedAccountDirectory() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let account = CodexAccount(email: "../outside@example.com")
        let rawFallbackDirectoryURL = codexHomeURL.appendingPathComponent("outside@example.com", isDirectory: true)
        try FileManager.default.createDirectory(at: rawFallbackDirectoryURL, withIntermediateDirectories: true)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )
        store.auth.applyPersistedAccountStates([savedAccountPayload(from: account)])

        try await store.removeAccount(accountKey: account.accountKey)

        #expect(FileManager.default.fileExists(atPath: rawFallbackDirectoryURL.path))
    }

    @Test func liveStoreEncodesSpecialSavedAccountDirectoryNames() async throws {
        let homeURL = try temporaryHome()
        let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
        let accountsURL = codexHomeURL.appendingPathComponent("accounts", isDirectory: true)
        try FileManager.default.createDirectory(at: accountsURL, withIntermediateDirectories: true)
        let sentinelURL = codexHomeURL.appendingPathComponent("sentinel.txt")
        try Data("keep".utf8).write(to: sentinelURL)

        let dotAccount = CodexAccount(email: ".")
        let dotDotAccount = CodexAccount(email: "..")
        let dotDirectoryURL = accountsURL.appendingPathComponent("%2E", isDirectory: true)
        let dotDotDirectoryURL = accountsURL.appendingPathComponent("%2E%2E", isDirectory: true)
        try FileManager.default.createDirectory(at: dotDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dotDotDirectoryURL, withIntermediateDirectories: true)
        let store = CodexReviewStore.makeLiveStoreForTesting(
            environment: ["HOME": homeURL.path],
            webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
            transport: FakeJSONRPCTransport()
        )
        store.auth.applyPersistedAccountStates([
            savedAccountPayload(from: dotAccount),
            savedAccountPayload(from: dotDotAccount),
        ])

        try await store.removeAccount(accountKey: dotAccount.accountKey)
        try await store.removeAccount(accountKey: dotDotAccount.accountKey)

        #expect(FileManager.default.fileExists(atPath: codexHomeURL.path))
        #expect(FileManager.default.fileExists(atPath: accountsURL.path))
        #expect(FileManager.default.fileExists(atPath: sentinelURL.path))
        #expect(FileManager.default.fileExists(atPath: dotDirectoryURL.path) == false)
        #expect(FileManager.default.fileExists(atPath: dotDotDirectoryURL.path) == false)
    }
}

private struct TestLoginCompletedNotification: Encodable, Sendable {
    var loginID: String?
    var success: Bool
    var error: String?

    init(loginID: String?, success: Bool, error: String? = nil) {
        self.loginID = loginID
        self.success = success
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case loginID = "loginId"
        case success
        case error
    }
}

private struct TestRateLimitsUpdatedNotification: Encodable, Sendable {
    var rateLimits: AppServerAPI.Account.RateLimits.Snapshot
}

@MainActor
private final class FakeWebAuthenticationSessions {
    private var session: FakeWebAuthenticationSession?
    private var sessionCount = 0
    private var waiters: [CheckedContinuation<FakeWebAuthenticationSession, Never>] = []

    var createdSessionCount: Int {
        sessionCount
    }

    func makeSession(
        url _: URL,
        callbackScheme _: String,
        browserSessionPolicy _: CodexReviewNativeAuthentication.Configuration.BrowserSessionPolicy,
        presentationAnchorProvider _: @escaping @MainActor @Sendable () -> ASPresentationAnchor?
    ) async throws -> any CodexReviewNativeAuthentication.WebSession {
        let session = FakeWebAuthenticationSession()
        sessionCount += 1
        self.session = session
        let waiters = waiters
        self.waiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume(returning: session)
        }
        return session
    }

    func waitForSession() async -> FakeWebAuthenticationSession {
        if let session {
            return session
        }
        return await withCheckedContinuation { continuation in
            if let session {
                continuation.resume(returning: session)
            } else {
                waiters.append(continuation)
            }
        }
    }
}

@MainActor
private final class FakeExternalURLOpener {
    private(set) var openedURLs: [URL] = []

    func open(_ url: URL) {
        openedURLs.append(url)
    }
}

@MainActor
private final class FakeWebAuthenticationSession: CodexReviewNativeAuthentication.WebSession {
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var callbackWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationGate: AsyncGate?
    private(set) var isCancelled = false

    func waitForCallbackURL() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            callbackContinuation = continuation
            let waiters = callbackWaiters
            callbackWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters {
                waiter.resume()
            }
        }
    }

    func cancel() async {
        isCancelled = true
        await cancellationGate?.waitIgnoringCancellation()
        resume(throwing: CodexReviewNativeAuthenticationError.cancelled)
    }

    func holdCancellation(on gate: AsyncGate) {
        cancellationGate = gate
    }

    func closeFromAuthenticationWindow() async {
        resume(throwing: CodexReviewNativeAuthenticationError.cancelled)
    }

    func complete(with url: URL) {
        callbackContinuation?.resume(returning: url)
        callbackContinuation = nil
    }

    func waitUntilWaitingForCallback() async {
        if callbackContinuation != nil {
            return
        }
        await withCheckedContinuation { continuation in
            if callbackContinuation != nil {
                continuation.resume()
            } else {
                callbackWaiters.append(continuation)
            }
        }
    }

    private func resume(throwing error: Error) {
        callbackContinuation?.resume(throwing: error)
        callbackContinuation = nil
    }
}

private func enqueueRuntimeStartResponses(
    _ transport: FakeJSONRPCTransport,
    accountEmail: String? = nil,
    config: AppServerAPI.Config.Snapshot = .init(model: "gpt-5")
) async throws {
    try await transport.enqueue(
        AppServerAPI.Initialize.Response(codexHome: "/tmp/codex"),
        for: "initialize"
    )
    if let accountEmail {
        try await transport.enqueue(
            AppServerAPI.Account.Read.Response(
                account: .chatGPT(email: accountEmail, planType: "pro")
            ),
            for: "account/read"
        )
        try await transport.enqueue(
            AppServerAPI.Account.RateLimits.Response(rateLimits: .init(
                limitID: "codex",
                primary: .init(usedPercent: 10, windowDurationMins: 300)
            )),
            for: "account/rateLimits/read"
        )
    } else {
        try await transport.enqueue(AppServerAPI.Account.Read.Response(), for: "account/read")
    }
    try await transport.enqueue(
        AppServerAPI.Config.Read.Response(config: config),
        for: "config/read"
    )
    try await transport.enqueue(AppServerAPI.Model.List.Response(data: []), for: "model/list")
}

private func makeLiveRouteReviewStartRequest(
    jobID: String
) -> CodexReviewBackendModel.Review.Start {
    .init(
        jobID: jobID,
        sessionID: "route-session",
        request: .init(cwd: "/tmp/project", target: .uncommittedChanges),
        model: "gpt-5"
    )
}

private func enqueueLiveRouteReviewStartResponses(
    _ transport: FakeJSONRPCTransport,
    threadID: String,
    turnID: String
) async throws {
    try await transport.enqueue(
        AppServerAPI.Thread.Start.Response(threadID: threadID, model: "gpt-5"),
        for: "thread/start"
    )
    try await transport.enqueue(
        AppServerAPI.Turn.Start.Response(turnID: turnID),
        for: "turn/start"
    )
}

private func enqueueReviewCleanupResponses(
    _ transport: FakeJSONRPCTransport
) async throws {
    try await transport.enqueue(
        AppServerAPI.Thread.Unsubscribe.Response(status: .unsubscribed),
        for: "thread/unsubscribe"
    )
}

private func makeRecoveryCandidate(
    for run: CodexReviewBackendModel.Review.Run
) async throws -> ReviewRecoveryCandidate {
    let admission = ReviewStartAdmission()
    try await admission.recordPreparedRecoveryRun(run)
    try await admission.admitReviewStartDispatch(for: run)
    try await admission.recordActiveRun(run)
    let requestStarted = AsyncGate()
    let task = Task {
        try await admission.beginRecovery(
            run,
            trigger: .sameAccountRestart,
            request: { _, _ in await requestStarted.open() }
        )
    }
    await requestStarted.wait()
    try await admission.recordCanonicalTerminal(
        .interrupted(.server(message: "Prepare replacement")),
        for: run
    )
    guard case .replacement(let candidate) = try await task.value else {
        throw ReviewAttemptContractFailure(message: "Expected a recovery candidate.")
    }
    return candidate
}

@MainActor
private struct LiveTypedRecoveryFixture {
    var store: CodexReviewStore
    var source: FakeJSONRPCTransport
    var destination: FakeJSONRPCTransport
    var request: CodexReviewBackendModel.Review.Start
    var prepared: PreparedReviewRecovery
    var destinationGeneration: ReviewRuntimeGeneration
}
@MainActor
private func makeLiveTypedRecoveryFixture(
    outcomeUnknown: Bool = false
) async throws -> LiveTypedRecoveryFixture {
    let source = FakeJSONRPCTransport()
    let destination = FakeJSONRPCTransport()
    try await enqueueRuntimeStartResponses(source)
    try await enqueueRuntimeStartResponses(destination)
    try await enqueueLiveRouteReviewStartResponses(
        source,
        threadID: "typed-stage-thread",
        turnID: "typed-stage-source-turn"
    )
    try await destination.enqueue(EmptyResponse(), for: "thread/resume")
    if outcomeUnknown {
        await destination.enqueueCancellation(for: "turn/start")
    } else {
        try await destination.enqueue(
            AppServerAPI.Turn.Start.Response(turnID: "typed-stage-destination-turn"),
            for: "turn/start"
        )
    }
    try await enqueueReviewCleanupResponses(destination)
    var transports = [source, destination]
    let store = CodexReviewStore.makeLiveStoreForTesting(
        environment: ["HOME": try temporaryHome().path],
        webAuthenticationSessionFactory: FakeWebAuthenticationSessions().makeSession,
        transportFactory: { _ in transports.removeFirst() }
    )
    await store.start()
    let request = makeLiveRouteReviewStartRequest(jobID: "job-typed-stage")
    let attempt = try await store.backend.startReview(
        request,
        admission: ReviewStartAdmission()
    )
    let candidate = try await makeRecoveryCandidate(for: attempt.run)
    let prepared = try await store.backend.prepareReviewRecovery(candidate)
    await store.restart()
    return .init(
        store: store,
        source: source,
        destination: destination,
        request: request,
        prepared: prepared,
        destinationGeneration: .init(rawValue: store.runtimeLifecycleAdmissionGeneration)
    )
}

private func temporaryHome() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-review-host-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeRegistry(
    homeURL: URL,
    activeAccountKey: String?,
    accounts: [String]
) throws {
    try writeRegistryRecords(
        homeURL: homeURL,
        activeAccountKey: activeAccountKey,
        records: accounts.map { email in
            [
                "accountKey": email,
                "kind": "chatgpt",
                "email": email,
                "planType": "pro",
            ]
        }
    )
}

private func writeRegistryRecords(
    homeURL: URL,
    activeAccountKey: String?,
    records: [[String: Any]]
) throws {
    let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
    let registryURL = codexHomeURL
        .appendingPathComponent("accounts", isDirectory: true)
        .appendingPathComponent("registry.json")
    try FileManager.default.createDirectory(
        at: registryURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    let data = try JSONSerialization.data(withJSONObject: [
        "activeAccountKey": activeAccountKey as Any,
        "accounts": records,
    ])
    try data.write(to: registryURL)
}

private func writeSavedAccountAuth(homeURL: URL, accountKey: String) throws {
    let codexHomeURL = homeURL.appendingPathComponent(".codex_review", isDirectory: true)
    let authURL = codexHomeURL
        .appendingPathComponent("accounts", isDirectory: true)
        .appendingPathComponent(pathComponent(forAccountKey: accountKey), isDirectory: true)
        .appendingPathComponent("auth.json")
    try FileManager.default.createDirectory(
        at: authURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data("{\"tokens\":{\"id_token\":\"\(accountKey)\"}}".utf8).write(to: authURL)
}

private func savedAccountAuth(homeURL: URL, accountKey: String) throws -> Data {
    try Data(contentsOf: homeURL
        .appendingPathComponent(".codex_review", isDirectory: true)
        .appendingPathComponent("accounts", isDirectory: true)
        .appendingPathComponent(pathComponent(forAccountKey: accountKey), isDirectory: true)
        .appendingPathComponent("auth.json"))
}

private func activeAccountKey(homeURL: URL) throws -> String? {
    let registryURL = homeURL
        .appendingPathComponent(".codex_review", isDirectory: true)
        .appendingPathComponent("accounts", isDirectory: true)
        .appendingPathComponent("registry.json")
    let data = try Data(contentsOf: registryURL)
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return object["activeAccountKey"] as? String
}

private func pathComponent(forAccountKey accountKey: String) -> String {
    accountKey
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~")))
        ?? accountKey
}

private func startMCPReview(endpoint: URL) async throws -> String {
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
    request.setValue("2026-07-28", forHTTPHeaderField: "MCP-Protocol-Version")
    request.setValue("tools/call", forHTTPHeaderField: "Mcp-Method")
    request.setValue("review_start", forHTTPHeaderField: "Mcp-Name")
    request.setValue("Bearer \(UUID().uuidString)", forHTTPHeaderField: "Authorization")
    request.httpBody = try JSONSerialization.data(withJSONObject: [
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": [
            "_meta": [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:] as [String: Any],
            ],
            "name": "review_start",
            "arguments": ["cwd": "/tmp/project", "target": ["type": "uncommittedChanges"]],
        ],
    ])
    let (data, response) = try await URLSession.shared.data(for: request)
    let httpResponse = try #require(response as? HTTPURLResponse)
    #expect(httpResponse.statusCode == 200)
    let reply = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let result = try #require(reply["result"] as? [String: Any])
    let content = try #require(result["structuredContent"] as? [String: Any])
    let lifecycle = try #require(content["lifecycle"] as? [String: Any])
    return try #require(lifecycle["status"] as? String)
}

private func emitInterruptedTurn(
    _ transport: FakeJSONRPCTransport,
    threadID: String,
    turnID: String,
    message: String
) async throws {
    try await transport.emitServerNotification(
        method: "turn/completed",
        params: InterruptedTurnNotification(
            threadID: threadID,
            turn: .init(id: turnID, error: .init(message: message))
        )
    )
}

@MainActor
private func waitForRuntimeLifecycleSettlement(
    _ store: CodexReviewStore
) async {
    while true {
        switch store.runtimeState {
        case .acquiring(_, _, let task),
             .replacing(_, let task),
             .tearingDown(_, _, _, _, let task):
            await task.value
        case .stopped, .running, .failed:
            return
        }
    }
}

private struct InterruptedTurnNotification: Encodable, Sendable {
    struct Turn: Encodable, Sendable {
        struct Error: Encodable, Sendable { let message: String }
        let id: String
        let status = "interrupted"
        let items: [String] = []
        let error: Error
    }

    let threadID: String
    let turn: Turn

    enum CodingKeys: String, CodingKey {
        case threadID = "threadId"
        case turn
    }
}

private func failedMessage(from phase: CodexReviewAuthModel.Phase) -> String? {
    guard case .failed(let message) = phase else {
        return nil
    }
    return message
}

@MainActor
private final class ControlledMCPHTTPServer: CodexReviewMCPHTTPServing {
    let endpoint: URL
    private let startFailure: HostCloseFailure?
    private let stopFailure: HostCloseFailure?
    private let stopGate: AsyncGate?
    private(set) var startCallCount = 0
    private(set) var stopCallCount = 0

    init(
        endpoint: URL,
        startFailure: HostCloseFailure? = nil,
        stopFailure: HostCloseFailure? = nil,
        stopGate: AsyncGate? = nil
    ) {
        self.endpoint = endpoint
        self.startFailure = startFailure
        self.stopFailure = stopFailure
        self.stopGate = stopGate
    }

    var url: URL {
        get async {
            endpoint
        }
    }

    func start() async throws {
        startCallCount += 1
        if let startFailure {
            throw startFailure
        }
    }

    func stop() async throws {
        stopCallCount += 1
        if let stopGate {
            await stopGate.wait()
        }
        if let stopFailure {
            throw stopFailure
        }
    }
}

private final class NoopMCPHTTPServer: CodexReviewMCPHTTPServing, @unchecked Sendable {
    private let endpoint: URL

    init(endpoint: URL) {
        self.endpoint = endpoint
    }

    var url: URL {
        get async {
            endpoint
        }
    }

    func start() async throws {}

    func stop() async throws {}
}

@MainActor
private func waitUntil(_ condition: @escaping () -> Bool) async {
    for _ in 0..<100 where condition() == false {
        await Task.yield()
    }
}

@MainActor
private func waitUntil(_ condition: @escaping () async -> Bool) async {
    for _ in 0..<100 where await condition() == false {
        await Task.yield()
    }
}

@MainActor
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
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func waitForTaskValue<T: Sendable>(
    _ task: Task<T, any Error>,
    timeout: Duration
) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask {
            try await task.value
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        let result = try await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

private actor CompletionFlag {
    private var completed = false

    func complete() {
        completed = true
    }

    func isCompleted() -> Bool {
        completed
    }
}

private actor DelayedCloseConfirmationTransport: JSONRPC.Transport {
    let base: FakeJSONRPCTransport
    private var processTerminated = false
    private(set) var closeCalls = 0

    init(base: FakeJSONRPCTransport) { self.base = base }
    func send(_ request: JSONRPC.Request) async throws -> Data { try await base.send(request) }
    func notify(_ notification: JSONRPC.Notification) async throws { try await base.notify(notification) }
    func notificationStream() async -> AsyncThrowingStream<JSONRPC.ReceivedNotification, Error> { await base.notificationStream() }
    func notificationHighWatermark() async -> JSONRPC.NotificationReceipt { await base.notificationHighWatermark() }
    func close() async throws {
        closeCalls += 1
        try await base.close()
        throw HostCloseFailure.injected
    }
    func confirmClosed() async throws {
        guard processTerminated else { throw HostCloseFailure.injected }
    }
    func finishProcessTermination() { processTerminated = true }
}
