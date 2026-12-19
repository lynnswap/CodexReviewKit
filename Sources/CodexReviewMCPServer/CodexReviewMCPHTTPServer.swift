import Darwin
import Foundation
import MCP
import OSLog
import CodexReview
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

private let logger = Logger(subsystem: "CodexReviewKit", category: "mcp-http")

package extension CodexReviewMCPHTTPServer {
    enum Error: Swift.Error, LocalizedError, Equatable, Sendable {
        case addressInUse(host: String, port: Int)

        package static func classifyStartError(
            _ error: Swift.Error,
            configuration: CodexReviewMCPHTTPServer.Configuration
        ) -> Swift.Error {
            if let ioError = error as? IOError,
               ioError.errnoCode == EADDRINUSE
            {
                return Self.addressInUse(
                    host: configuration.host,
                    port: configuration.port
                )
            }
            return error
        }

        package var errorDescription: String? {
            switch self {
            case .addressInUse(let host, let port):
                "MCP HTTP server address \(host):\(port) is already in use."
            }
        }
    }

    struct LifecycleError: Swift.Error, LocalizedError, Equatable, Sendable {
        package enum Resource: String, Equatable, Sendable {
            case listener
            case eventLoopGroup
        }

        package struct Failure: Equatable, Sendable {
            package let resource: Resource
            package let message: String

            package init(resource: Resource, message: String) {
                self.resource = resource
                self.message = message
            }
        }

        package let first: Failure
        package let additional: [Failure]

        package init(first: Failure, additional: [Failure] = []) {
            self.first = first
            self.additional = additional
        }

        package var failures: [Failure] {
            [first] + additional
        }

        package var errorDescription: String? {
            failures.map { "\($0.resource.rawValue): \($0.message)" }
                .joined(separator: "; ")
        }
    }
}

package extension CodexReviewMCPHTTPServer {
    struct Configuration: Sendable {
        package var host: String
        package var port: Int
        package var endpoint: String
        package var keepAliveInterval: Duration?
        package var boundedReviewWaitDuration: Duration
        package var maximumRequestBodyBytes: Int

        package init(
            host: String = "localhost",
            port: Int = 9417,
            endpoint: String = "/mcp",
            keepAliveInterval: Duration? = .seconds(30),
            boundedReviewWaitDuration: Duration = .seconds(540),
            maximumRequestBodyBytes: Int = 1_048_576
        ) {
            precondition(
                maximumRequestBodyBytes >= 0,
                "MCP HTTP Configuration owns a nonnegative request-body byte limit."
            )
            self.host = host
            self.port = port
            self.endpoint = endpoint.hasPrefix("/") ? endpoint : "/\(endpoint)"
            self.keepAliveInterval = keepAliveInterval
            self.boundedReviewWaitDuration = boundedReviewWaitDuration
            self.maximumRequestBodyBytes = maximumRequestBodyBytes
        }

        package func url(boundPort: Int? = nil) -> URL {
            var components = URLComponents()
            components.scheme = "http"
            components.host = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            components.port = boundPort ?? port
            components.path = endpoint
            return components.url!
        }
    }
}

private actor MCPHTTPLifecycleCompletionGate {
    private var shouldHoldNextCompletion = false
    private var releaseWasRequested = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var holdWaiters: [CheckedContinuation<Void, Never>] = []

    func holdNextCompletion() {
        precondition(
            shouldHoldNextCompletion == false && continuation == nil,
            "MCPHTTPLifecycleCompletionGate owns at most one held operation."
        )
        shouldHoldNextCompletion = true
        releaseWasRequested = false
    }

    func waitIfNeeded() async {
        guard shouldHoldNextCompletion else {
            return
        }
        shouldHoldNextCompletion = false
        let waiters = holdWaiters
        holdWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
        if releaseWasRequested {
            releaseWasRequested = false
            return
        }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func waitUntilHolding() async {
        if continuation != nil {
            return
        }
        await withCheckedContinuation { continuation in
            if self.continuation != nil {
                continuation.resume()
            } else {
                holdWaiters.append(continuation)
            }
        }
    }

    func release() {
        if let continuation {
            self.continuation = nil
            continuation.resume()
        } else if shouldHoldNextCompletion {
            releaseWasRequested = true
        }
    }
}

package actor CodexReviewMCPHTTPServer {
    private struct StartingGenerationFailure: Swift.Error, @unchecked Sendable {
        let primary: any Swift.Error
        let teardownResult: Result<Void, LifecycleError>
    }

    private typealias StartingGenerationResult = Result<RunningGeneration, StartingGenerationFailure>
    private typealias StoppingGenerationResult = Result<Void, LifecycleError>

    private final class StartingGeneration: @unchecked Sendable {
        let id: UInt64
        let networkResources: MCPHTTPNetworkResourceOwner
        let task: Task<StartingGenerationResult, Never>
        var admissionClosed = false

        init(
            id: UInt64,
            networkResources: MCPHTTPNetworkResourceOwner,
            task: Task<StartingGenerationResult, Never>
        ) {
            self.id = id
            self.networkResources = networkResources
            self.task = task
        }
    }

    private final class RunningGeneration: @unchecked Sendable {
        let id: UInt64
        let listeners: [any Channel]
        let eventLoopGroup: MultiThreadedEventLoopGroup
        let server: Server
        let transport: StatelessHTTPServerTransport
        let boundURL: URL
        let networkResources: MCPHTTPNetworkResourceOwner
        var admissionClosed = false
        var listenerCloseTask: Task<StoppingGenerationResult, Never>?

        init(
            id: UInt64,
            listeners: [any Channel],
            eventLoopGroup: MultiThreadedEventLoopGroup,
            server: Server,
            transport: StatelessHTTPServerTransport,
            boundURL: URL,
            networkResources: MCPHTTPNetworkResourceOwner
        ) {
            self.id = id
            self.listeners = listeners
            self.eventLoopGroup = eventLoopGroup
            self.server = server
            self.transport = transport
            self.boundURL = boundURL
            self.networkResources = networkResources
        }
    }

    private enum LifecycleState {
        case stopped(StoppingGenerationResult)
        case starting(StartingGeneration)
        case running(RunningGeneration)
        case stopping(
            id: UInt64,
            resources: RunningGeneration?,
            task: Task<StoppingGenerationResult, Never>
        )
    }

    private let adapter: CodexReviewMCPServer
    private let configuration: CodexReviewMCPHTTPServer.Configuration
    private var lifecycleState: LifecycleState = .stopped(.success(()))
    private var nextGenerationID: UInt64 = 0
    private let startCompletionGate = MCPHTTPLifecycleCompletionGate()
    private let joinedStartCompletionGate = MCPHTTPLifecycleCompletionGate()
    private let stopCompletionGate = MCPHTTPLifecycleCompletionGate()
    private let writerFinalizationGate = MCPHTTPLifecycleCompletionGate()
    private let writerCompletionGate = MCPHTTPLifecycleCompletionGate()
    private let responseEndAcknowledgementGate = MCPHTTPLifecycleCompletionGate()
    private let responseEndWriteGate = MCPHTTPLifecycleCompletionGate()
    private let requestHandoffGate = MCPHTTPLifecycleCompletionGate()
    private let responseBackpressureProbe = MCPHTTPResponseBackpressureProbe()
    private var eventLoopGroupShutdownCount = 0
    private var nextListenerCloseFailureForTesting: LifecycleError.Failure?
    private var nextEventLoopGroupShutdownFailureForTesting: LifecycleError.Failure?
    private var lastStartingAdmissionClosedGenerationID: UInt64?
    private var startingAdmissionCloseWaiters: [CheckedContinuation<Void, Never>] = []
    private var didStartJoinStoppingGeneration = false
    private var startStoppingJoinWaiters: [CheckedContinuation<Void, Never>] = []
    private var didStopJoinStoppingGeneration = false
    private var stopStoppingJoinWaiters: [CheckedContinuation<Void, Never>] = []
    private var didStartJoinStartingGeneration = false
    private var startStartingJoinWaiters: [CheckedContinuation<Void, Never>] = []

    package init(
        adapter: CodexReviewMCPServer,
        configuration: CodexReviewMCPHTTPServer.Configuration = .init()
    ) {
        self.adapter = adapter
        self.configuration = configuration
    }

    package var url: URL {
        switch lifecycleState {
        case .running(let resources),
             .stopping(_, let resources?, _):
            resources.boundURL
        case .stopped, .starting, .stopping:
            configuration.url()
        }
    }

    package var endpoint: String {
        configuration.endpoint
    }

    // A single NIO bind resolves only one address. Keep the channels together
    // so preflight, startup rollback and shutdown cover the same loopbacks.
    private static func bind(
        _ bootstrap: ServerBootstrap,
        configuration: Configuration,
        listeners: inout [any Channel]
    ) async throws {
        let hosts = configuration.host.lowercased() == "localhost" ? ["127.0.0.1", "::1"] : [configuration.host]
        for host in hosts {
            let port = listeners.first?.localAddress?.port ?? configuration.port
            do {
                let channel = try await bootstrap.bind(host: host, port: port).get()
                listeners.append(channel)
            } catch let error as IOError where hosts.count > 1 &&
                (error.errnoCode == EAFNOSUPPORT || error.errnoCode == EADDRNOTAVAIL) {
                if host == hosts.last && listeners.isEmpty { throw error }
            }
        }
    }

    package static func checkBind(
        configuration: CodexReviewMCPHTTPServer.Configuration
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 1)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.close(mode: .all)
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)

        var listeners: [any Channel] = []
        do {
            try await bind(bootstrap, configuration: configuration, listeners: &listeners)
            for listener in listeners { try? await listener.close() }
            try? await group.shutdownGracefully()
        } catch {
            for listener in listeners { try? await listener.close() }
            try? await group.shutdownGracefully()
            throw CodexReviewMCPHTTPServer.Error.classifyStartError(
                error,
                configuration: configuration
            )
        }
    }

    package func start() async throws {
        while true {
            switch lifecycleState {
            case .stopped(let result):
                try result.get()
                nextGenerationID &+= 1
                let id = nextGenerationID
                let networkResources = MCPHTTPNetworkResourceOwner(generationID: id)
                let task = Task<StartingGenerationResult, Never> { [self] in
                    await performStartGeneration(
                        id: id,
                        networkResources: networkResources
                    )
                }
                let operation = StartingGeneration(
                    id: id,
                    networkResources: networkResources,
                    task: task
                )
                lifecycleState = .starting(operation)
                let result = await task.value
                try publishStartResult(result, operation: operation)
                return

            case .starting(let operation):
                recordStartJoinedStartingGenerationForTesting()
                await joinedStartCompletionGate.waitIfNeeded()
                let result = await operation.task.value
                try publishStartResult(result, operation: operation)
                return

            case .running(let resources):
                guard resources.admissionClosed == false else {
                    throw CancellationError()
                }
                return

            case .stopping(let id, _, let task):
                recordStartJoinedStoppingGenerationForTesting()
                let result = await task.value
                finishStopIfCurrent(id: id, result: result)
                try result.get()
            }
        }
    }

    private func performStartGeneration(
        id: UInt64,
        networkResources: MCPHTTPNetworkResourceOwner
    ) async -> StartingGenerationResult {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let maximumRequestBodyBytes = configuration.maximumRequestBodyBytes
        let responseBackpressureProbe = responseBackpressureProbe
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                guard let connection = networkResources.admitConnection(channel) else {
                    return channel.close(mode: .all)
                }
                return channel.pipeline.configureHTTPServerPipeline().flatMapThrowing {
                    let pipeline = channel.pipeline.syncOperations
                    let pipelining = try pipeline.handler(type: HTTPServerPipelineHandler.self)
                    let input = MCPHTTPReadAhead()
                    try pipeline.addHandler(input, position: .before(pipelining))
                    try pipeline.addHandler(CodexReviewMCPHTTPHandler(
                        server: self,
                        connection: connection,
                        input: input,
                        maximumRequestBodyBytes: maximumRequestBodyBytes,
                        responseBackpressureProbe: responseBackpressureProbe
                    ))
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)

        let server = await CodexReviewMCP.makeServer(
            adapter: adapter,
            boundedReviewWaitDuration: configuration.boundedReviewWaitDuration,
            networkResources: networkResources
        )
        var listeners: [any Channel] = []
        do {
            try Task.checkCancellation()
            try await Self.bind(bootstrap, configuration: configuration, listeners: &listeners)
            await startCompletionGate.waitIfNeeded()
            try Task.checkCancellation()
            let actualPort = listeners.first?.localAddress?.port
            let transport = StatelessHTTPServerTransport(
                validators: validators(port: actualPort ?? configuration.port),
                keepAliveInterval: configuration.keepAliveInterval
            )
            try await server.start(transport: transport)
            return .success(RunningGeneration(
                id: id,
                listeners: listeners,
                eventLoopGroup: group,
                server: server,
                transport: transport,
                boundURL: configuration.url(boundPort: actualPort),
                networkResources: networkResources
            ))
        } catch {
            var failures: [LifecycleError.Failure] = []
            let closingNetworkResources = networkResources.beginServerStopDrain()
            for listener in listeners {
                do {
                    try await listener.close()
                } catch {
                    failures.append(.init(
                        resource: .listener,
                        message: error.localizedDescription
                    ))
                }
            }
            if !listeners.isEmpty, let listenerFailure = consumeListenerCloseFailureForTesting() {
                failures.append(listenerFailure)
            }
            await closingNetworkResources.waitUntilClosed()
            await server.stop()
            do {
                try await group.shutdownGracefully()
            } catch {
                failures.append(.init(
                    resource: .eventLoopGroup,
                    message: error.localizedDescription
                ))
            }
            if let groupFailure = consumeEventLoopGroupShutdownFailureForTesting() {
                failures.append(groupFailure)
            }
            return .failure(.init(
                primary: CodexReviewMCPHTTPServer.Error.classifyStartError(
                    error,
                    configuration: configuration
                ),
                teardownResult: lifecycleResult(failures)
            ))
        }
    }

    private func publishStartResult(
        _ result: StartingGenerationResult,
        operation: StartingGeneration
    ) throws {
        switch result {
        case .success(let resources):
            if case .running(let current) = lifecycleState,
               current === resources {
                return
            }
            if case .stopping(_, let current?, _) = lifecycleState,
               current === resources {
                return
            }
            guard case .starting(let current) = lifecycleState,
                  current === operation,
                  operation.admissionClosed == false else {
                throw CancellationError()
            }
            lifecycleState = .running(resources)
            logger.info(
                "MCP Streamable HTTP server listening at \(resources.boundURL.absoluteString, privacy: .public)"
            )
        case .failure(let failure):
            if case .starting(let current) = lifecycleState,
               current === operation {
                lifecycleState = .stopped(failure.teardownResult)
            }
            throw failure.primary
        }
    }

    package func stop() async throws {
        let id: UInt64
        let task: Task<StoppingGenerationResult, Never>
        switch lifecycleState {
        case .stopped(let result):
            try result.get()
            return

        case .stopping(let currentID, _, let currentTask):
            recordStopJoinedStoppingGenerationForTesting()
            id = currentID
            task = currentTask

        case .running(let resources):
            resources.admissionClosed = true
            let closingNetworkResources = resources.networkResources.beginServerStopDrain()
            id = resources.id
            let groupFailure = consumeEventLoopGroupShutdownFailureForTesting()
            let newTask = Task<StoppingGenerationResult, Never> { [self] in
                await performStopGeneration(
                    resources,
                    closingNetworkResources: closingNetworkResources,
                    injectedGroupFailure: groupFailure
                )
            }
            lifecycleState = .stopping(
                id: id,
                resources: resources,
                task: newTask
            )
            task = newTask

        case .starting(let operation):
            let closingNetworkResources = closeStartingAdmission(operation)
            id = operation.id
            let newTask = Task<StoppingGenerationResult, Never> { [self] in
                switch await operation.task.value {
                case .success(let resources):
                    resources.admissionClosed = true
                    return await performStopGeneration(
                        resources,
                        closingNetworkResources: closingNetworkResources,
                        injectedGroupFailure: consumeEventLoopGroupShutdownFailureForTesting()
                    )
                case .failure(let failure):
                    return failure.teardownResult
                }
            }
            lifecycleState = .stopping(id: id, resources: nil, task: newTask)
            task = newTask
        }

        let result = await task.value
        finishStopIfCurrent(id: id, result: result)
        try result.get()
    }

    package func closeAdmission() async {
        switch lifecycleState {
        case .stopped:
            return
        case .starting(let operation):
            let closingNetworkResources = closeStartingAdmission(operation)
            let id = operation.id
            let task = Task<StoppingGenerationResult, Never> { [self] in
                switch await operation.task.value {
                case .success(let resources):
                    resources.admissionClosed = true
                    return await performStopGeneration(
                        resources,
                        closingNetworkResources: closingNetworkResources,
                        injectedGroupFailure: consumeEventLoopGroupShutdownFailureForTesting()
                    )
                case .failure(let failure):
                    return failure.teardownResult
                }
            }
            lifecycleState = .stopping(id: id, resources: nil, task: task)
            let result = await task.value
            finishStopIfCurrent(id: id, result: result)
        case .running(let resources):
            resources.admissionClosed = true
            resources.networkResources.closeAdmission()
            _ = await listenerCloseTask(for: resources).value
        case .stopping(let id, _, let task):
            let result = await task.value
            finishStopIfCurrent(id: id, result: result)
        }
    }

    private func closeStartingAdmission(
        _ operation: StartingGeneration
    ) -> MCPHTTPNetworkResourceOwner.ClosingGeneration {
        let closingNetworkResources = operation.networkResources.beginServerStopDrain()
        if operation.admissionClosed == false {
            operation.admissionClosed = true
            operation.task.cancel()
            lastStartingAdmissionClosedGenerationID = operation.id
            let waiters = startingAdmissionCloseWaiters
            startingAdmissionCloseWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters {
                waiter.resume()
            }
        }
        return closingNetworkResources
    }

    private func performStopGeneration(
        _ resources: RunningGeneration,
        closingNetworkResources: MCPHTTPNetworkResourceOwner.ClosingGeneration,
        injectedGroupFailure: LifecycleError.Failure?
    ) async -> StoppingGenerationResult {
        let listenerCloseTask = listenerCloseTask(for: resources)
        let listenerResult = await listenerCloseTask.value
        await closingNetworkResources.waitUntilClosed()
        await resources.server.stop()
        await stopCompletionGate.waitIfNeeded()

        var failures: [LifecycleError.Failure] = []
        if case .failure(let error) = listenerResult {
            failures.append(contentsOf: error.failures)
        }
        do {
            try await resources.eventLoopGroup.shutdownGracefully()
        } catch {
            failures.append(.init(
                resource: .eventLoopGroup,
                message: error.localizedDescription
            ))
        }
        if let injectedGroupFailure {
            failures.append(injectedGroupFailure)
        }
        eventLoopGroupShutdownCount += 1
        logger.info("MCP Streamable HTTP server stopped")
        return lifecycleResult(failures)
    }

    private func listenerCloseTask(
        for resources: RunningGeneration
    ) -> Task<StoppingGenerationResult, Never> {
        if let listenerCloseTask = resources.listenerCloseTask {
            return listenerCloseTask
        }
        let listeners = resources.listeners
        let injectedFailure = consumeListenerCloseFailureForTesting()
        let task = Task<StoppingGenerationResult, Never> {
            var failures: [LifecycleError.Failure] = []
            for listener in listeners {
                do {
                    try await listener.close()
                } catch {
                    failures.append(.init(
                        resource: .listener,
                        message: error.localizedDescription
                    ))
                }
            }
            if let injectedFailure {
                failures.append(injectedFailure)
            }
            guard let first = failures.first else {
                return .success(())
            }
            return .failure(.init(
                first: first,
                additional: Array(failures.dropFirst())
            ))
        }
        resources.listenerCloseTask = task
        return task
    }

    private func finishStopIfCurrent(
        id: UInt64,
        result: StoppingGenerationResult
    ) {
        guard case .stopping(let currentID, _, _) = lifecycleState,
              currentID == id else {
            return
        }
        lifecycleState = .stopped(result)
    }

    private func lifecycleResult(
        _ failures: [LifecycleError.Failure]
    ) -> StoppingGenerationResult {
        guard let first = failures.first else {
            return .success(())
        }
        return .failure(.init(
            first: first,
            additional: Array(failures.dropFirst())
        ))
    }

    private func consumeListenerCloseFailureForTesting() -> LifecycleError.Failure? {
        defer { nextListenerCloseFailureForTesting = nil }
        return nextListenerCloseFailureForTesting
    }

    private func consumeEventLoopGroupShutdownFailureForTesting() -> LifecycleError.Failure? {
        defer { nextEventLoopGroupShutdownFailureForTesting = nil }
        return nextEventLoopGroupShutdownFailureForTesting
    }

    private func recordStartJoinedStoppingGenerationForTesting() {
        didStartJoinStoppingGeneration = true
        let waiters = startStoppingJoinWaiters
        startStoppingJoinWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func recordStartJoinedStartingGenerationForTesting() {
        didStartJoinStartingGeneration = true
        let waiters = startStartingJoinWaiters
        startStartingJoinWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func recordStopJoinedStoppingGenerationForTesting() {
        didStopJoinStoppingGeneration = true
        let waiters = stopStoppingJoinWaiters
        stopStoppingJoinWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    package func holdNextStartCompletionForTesting() async {
        lastStartingAdmissionClosedGenerationID = nil
        didStartJoinStartingGeneration = false
        await startCompletionGate.holdNextCompletion()
    }

    package func waitUntilStartCompletionIsHeldForTesting() async {
        await startCompletionGate.waitUntilHolding()
    }

    package func releaseStartCompletionForTesting() async {
        await startCompletionGate.release()
    }

    package func holdNextRequestHandoffForTesting() async {
        await requestHandoffGate.holdNextCompletion()
    }

    package func waitUntilRequestHandoffIsHeldForTesting() async {
        await requestHandoffGate.waitUntilHolding()
    }

    package func releaseRequestHandoffForTesting() async {
        await requestHandoffGate.release()
    }

    package func waitUntilStartingGenerationAdmissionIsClosedForTesting() async {
        if lastStartingAdmissionClosedGenerationID != nil {
            return
        }
        await withCheckedContinuation { continuation in
            if lastStartingAdmissionClosedGenerationID != nil {
                continuation.resume()
            } else {
                startingAdmissionCloseWaiters.append(continuation)
            }
        }
    }

    package func waitUntilStartJoinsStartingGenerationForTesting() async {
        if didStartJoinStartingGeneration {
            return
        }
        await withCheckedContinuation { continuation in
            if didStartJoinStartingGeneration {
                continuation.resume()
            } else {
                startStartingJoinWaiters.append(continuation)
            }
        }
    }

    package func holdNextJoinedStartCompletionForTesting() async {
        await joinedStartCompletionGate.holdNextCompletion()
    }

    package func waitUntilJoinedStartCompletionIsHeldForTesting() async {
        await joinedStartCompletionGate.waitUntilHolding()
    }

    package func releaseJoinedStartCompletionForTesting() async {
        await joinedStartCompletionGate.release()
    }

    package func holdNextStopCompletionForTesting() async {
        didStartJoinStoppingGeneration = false
        didStopJoinStoppingGeneration = false
        await stopCompletionGate.holdNextCompletion()
    }

    package func waitUntilStopCompletionIsHeldForTesting() async {
        await stopCompletionGate.waitUntilHolding()
    }

    package func releaseStopCompletionForTesting() async {
        await stopCompletionGate.release()
    }

    package func waitUntilStartJoinsStoppingGenerationForTesting() async {
        if didStartJoinStoppingGeneration {
            return
        }
        await withCheckedContinuation { continuation in
            if didStartJoinStoppingGeneration {
                continuation.resume()
            } else {
                startStoppingJoinWaiters.append(continuation)
            }
        }
    }

    package func waitUntilStopJoinsStoppingGenerationForTesting() async {
        if didStopJoinStoppingGeneration {
            return
        }
        await withCheckedContinuation { continuation in
            if didStopJoinStoppingGeneration {
                continuation.resume()
            } else {
                stopStoppingJoinWaiters.append(continuation)
            }
        }
    }

    package func injectNextListenerCloseFailureForTesting(_ message: String) {
        nextListenerCloseFailureForTesting = .init(
            resource: .listener,
            message: message
        )
    }

    package func injectNextEventLoopGroupShutdownFailureForTesting(_ message: String) {
        nextEventLoopGroupShutdownFailureForTesting = .init(
            resource: .eventLoopGroup,
            message: message
        )
    }

    package func currentGenerationIDForTesting() -> UInt64? {
        switch lifecycleState {
        case .starting(let operation):
            operation.id
        case .running(let resources):
            resources.id
        case .stopping(let id, _, _):
            id
        case .stopped:
            nil
        }
    }

    package func networkResourceSnapshotForTesting() -> MCPHTTPNetworkResourceOwner.Snapshot? {
        switch lifecycleState {
        case .starting(let operation):
            operation.networkResources.snapshot()
        case .running(let resources):
            resources.networkResources.snapshot()
        case .stopping(_, let resources?, _):
            resources.networkResources.snapshot()
        case .stopping, .stopped:
            nil
        }
    }

    package func waitForNetworkCloseWaiterRegistrationForTesting()
        async -> MCPHTTPNetworkResourceOwner.CloseWaiterRegistration
    {
        let networkResources: MCPHTTPNetworkResourceOwner?
        switch lifecycleState {
        case .starting(let operation):
            networkResources = operation.networkResources
        case .running(let resources):
            networkResources = resources.networkResources
        case .stopping(_, let resources?, _):
            networkResources = resources.networkResources
        case .stopping, .stopped:
            networkResources = nil
        }
        guard let networkResources else {
            preconditionFailure("An active MCP generation owns the network close waiter.")
        }
        return await networkResources.waitForCloseWaiterRegistrationForTesting()
    }

    package func holdNextWriterCompletionForTesting() async {
        await writerCompletionGate.holdNextCompletion()
    }

    package func holdNextWriterFinalizationForTesting() async {
        await writerFinalizationGate.holdNextCompletion()
    }

    package func waitUntilWriterFinalizationIsHeldForTesting() async {
        await writerFinalizationGate.waitUntilHolding()
    }

    package func releaseWriterFinalizationForTesting() async {
        await writerFinalizationGate.release()
    }

    package func waitUntilWriterCompletionIsHeldForTesting() async {
        await writerCompletionGate.waitUntilHolding()
    }

    package func releaseWriterCompletionForTesting() async {
        await writerCompletionGate.release()
    }

    package func holdNextResponseEndAcknowledgementForTesting() async {
        await responseEndAcknowledgementGate.holdNextCompletion()
    }

    package func waitUntilResponseEndAcknowledgementIsHeldForTesting() async {
        await responseEndAcknowledgementGate.waitUntilHolding()
    }

    package func releaseResponseEndAcknowledgementForTesting() async {
        await responseEndAcknowledgementGate.release()
    }

    package func holdNextResponseEndWriteForTesting() async {
        await responseEndWriteGate.holdNextCompletion()
    }

    package func waitUntilResponseEndWriteIsHeldForTesting() async {
        await responseEndWriteGate.waitUntilHolding()
    }

    package func releaseResponseEndWriteForTesting() async {
        await responseEndWriteGate.release()
    }

    package func holdNextResponseBodyWriteForTesting() {
        responseBackpressureProbe.holdNextBodyWriteForTesting()
    }

    package func waitUntilResponseBodyWriteIsHeldForTesting() async {
        await responseBackpressureProbe.waitUntilBodyWriteIsHeldForTesting()
    }

    package func releaseResponseBodyWriteForTesting() {
        responseBackpressureProbe.releaseBodyWriteForTesting()
    }

    package func responseSourceReadCountForTesting() -> Int {
        responseBackpressureProbe.sourceReadCountForTesting()
    }

    fileprivate func waitAfterWriterCompletionForTesting() async {
        await writerCompletionGate.waitIfNeeded()
    }

    fileprivate func waitBeforeWriterFinalizationForTesting() async {
        await writerFinalizationGate.waitIfNeeded()
    }

    fileprivate func waitAfterResponseEndAcknowledgementForTesting() async {
        await responseEndAcknowledgementGate.waitIfNeeded()
    }

    fileprivate func waitBeforeResponseEndWriteForTesting() async {
        await responseEndWriteGate.waitIfNeeded()
    }

    package func eventLoopGroupShutdownCountForTesting() -> Int {
        eventLoopGroupShutdownCount
    }

    fileprivate func handleHTTPRequest(_ request: HTTPRequest) async -> HTTPResponse {
        let transport: StatelessHTTPServerTransport
        switch lifecycleState {
        case .running(let resources), .stopping(_, let resources?, _):
            transport = resources.transport
        case .stopped, .starting, .stopping:
            return .error(statusCode: 503, .internalError("MCP server is unavailable."))
        }
        await requestHandoffGate.waitIfNeeded()
        return await transport.handleRequest(request)
    }

    package func validators(port: Int) -> [any HTTPRequestValidator] {
        let portPattern = port > 0 ? String(port) : "*"
        let allowedHosts = Self.allowedHostPatterns(
            host: configuration.host,
            portPattern: portPattern
        )

        return [
            OriginValidator(
                allowedHosts: allowedHosts,
                allowedOrigins: allowedHosts.map { "http://\($0)" }
            ),
            AcceptHeaderValidator(mode: .requiresJSON),
            ContentTypeValidator(),
            ProtocolVersionValidator(),
        ]
    }

    private static func allowedHostPatterns(host: String, portPattern: String) -> [String] {
        var hosts: [String] = []

        func append(_ host: String) {
            let normalized = normalizedHostForValidation(host)
            guard normalized.isEmpty == false else {
                return
            }
            let pattern = "\(normalized):\(portPattern)"
            if hosts.contains(pattern) == false {
                hosts.append(pattern)
            }
        }

        append(host)
        if acceptsLoopbackAliases(host) {
            append("127.0.0.1")
            append("localhost")
            append("[::1]")
        }
        return hosts
    }

    private static func normalizedHostForValidation(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return ""
        }
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            return trimmed
        }
        if trimmed.contains(":") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    private static func acceptsLoopbackAliases(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unbracketed: String
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            unbracketed = String(trimmed.dropFirst().dropLast())
        } else {
            unbracketed = trimmed
        }
        return ["127.0.0.1", "localhost", "::1", "0.0.0.0", "::"].contains(unbracketed)
    }
}

private final class MCPHTTPResponseBackpressureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var sourceReadCount = 0
    private var holdNextBodyWrite = false
    private var releaseWasRequested = false
    private var bodyWriteContinuation: CheckedContinuation<Void, Never>?
    private var bodyWriteWaiters: [CheckedContinuation<Void, Never>] = []

    func holdNextBodyWriteForTesting() {
        lock.lock()
        precondition(holdNextBodyWrite == false && bodyWriteContinuation == nil)
        sourceReadCount = 0
        holdNextBodyWrite = true
        releaseWasRequested = false
        lock.unlock()
    }

    func recordSourceRead() {
        lock.lock()
        sourceReadCount += 1
        lock.unlock()
    }

    func waitBeforeBodyWriteIfNeeded() async {
        await withCheckedContinuation { continuation in
            let waiters: [CheckedContinuation<Void, Never>]
            lock.lock()
            guard holdNextBodyWrite else {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters = bodyWriteWaiters
            bodyWriteWaiters.removeAll(keepingCapacity: false)
            if releaseWasRequested {
                resetLocked()
                lock.unlock()
                for waiter in waiters { waiter.resume() }
                continuation.resume()
                return
            }
            bodyWriteContinuation = continuation
            lock.unlock()
            for waiter in waiters { waiter.resume() }
        }
    }

    func waitUntilBodyWriteIsHeldForTesting() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if bodyWriteContinuation != nil {
                lock.unlock()
                continuation.resume()
            } else {
                bodyWriteWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func releaseBodyWriteForTesting() {
        let continuation: CheckedContinuation<Void, Never>?
        lock.lock()
        guard holdNextBodyWrite else {
            lock.unlock()
            return
        }
        if let held = bodyWriteContinuation {
            bodyWriteContinuation = nil
            continuation = held
            resetLocked()
        } else {
            releaseWasRequested = true
            continuation = nil
        }
        lock.unlock()
        continuation?.resume()
    }

    func sourceReadCountForTesting() -> Int {
        lock.lock()
        let count = sourceReadCount
        lock.unlock()
        return count
    }

    private func resetLocked() {
        holdNextBodyWrite = false
        releaseWasRequested = false
    }
}

// SwiftNIO may decode several requests from one read. Count them before the
// pipelining handler buffers any that are waiting for a previous response.
private final class MCPHTTPReadAhead: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    private var outstanding = 0
    private weak var lastRequest: MCPHTTPNetworkResourceOwner.RequestOperation?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if case .head = unwrapInboundIn(data) {
            // SwiftNIO queues the next request and any following FIN until we reply.
            lastRequest?.requestSnapshot()
            outstanding += 1
        }
        context.fireChannelRead(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.fireChannelReadComplete()
        // A partial header produces no head yet. Let the decoder finish that
        // header, subject to its limits, but never read past a buffered head.
        if outstanding == 0, lastRequest != nil {
            context.read()
        }
    }

    func didDeliverRequest(
        _ request: MCPHTTPNetworkResourceOwner.RequestOperation,
        context: ChannelHandlerContext
    ) throws {
        outstanding -= 1
        guard outstanding == 0 else {
            request.requestSnapshot()
            return
        }
        lastRequest = request
        // Read past the pipelining pause once to observe a disconnect during a long wait.
        let pipeline = try context.pipeline.syncOperations.context(handlerType: HTTPServerPipelineHandler.self)
        pipeline.read()
    }
}

private final class CodexReviewMCPHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private enum RequestBodyResult: Sendable {
        case body(Data?)
        case payloadTooLarge
        case expectationFailed
        case cancelled
    }

    private final class RequestBodyReceipt: @unchecked Sendable {
        private let maximumByteCount: Int
        private let lock = NSLock()
        private var body = Data()
        private var result: RequestBodyResult?
        private var waiter: CheckedContinuation<RequestBodyResult, Never>?

        init(maximumByteCount: Int) {
            self.maximumByteCount = maximumByteCount
        }

        func receive(_ buffer: ByteBuffer) -> Bool {
            let readableByteCount = buffer.readableBytes
            guard readableByteCount > 0 else {
                return false
            }

            lock.lock()
            guard result == nil else {
                lock.unlock()
                return false
            }
            guard readableByteCount <= maximumByteCount - body.count else {
                lock.unlock()
                return true
            }
            body.append(contentsOf: buffer.readableBytesView)
            lock.unlock()
            return false
        }

        func finish() {
            let outcome: RequestBodyResult
            lock.lock()
            guard result == nil else {
                lock.unlock()
                return
            }
            outcome = .body(body.isEmpty ? nil : body)
            result = outcome
            body.removeAll(keepingCapacity: false)
            let continuation = waiter
            waiter = nil
            lock.unlock()
            continuation?.resume(returning: outcome)
        }

        func reject(_ outcome: RequestBodyResult) {
            let continuation: CheckedContinuation<RequestBodyResult, Never>?
            lock.lock()
            guard result == nil else {
                lock.unlock()
                return
            }
            result = outcome
            body.removeAll(keepingCapacity: false)
            continuation = waiter
            waiter = nil
            lock.unlock()
            continuation?.resume(returning: outcome)
        }

        func waitForResult() async -> RequestBodyResult {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if let result {
                        lock.unlock()
                        continuation.resume(returning: result)
                    } else {
                        precondition(
                            waiter == nil,
                            "One request operation owns the body receipt waiter."
                        )
                        waiter = continuation
                        lock.unlock()
                    }
                }
            } onCancel: {
                self.reject(.cancelled)
            }
        }
    }

    private enum RequestExpectation: Equatable {
        case none
        case continueRequest
        case unsupported
    }

    private struct ResponsePartWriter: @unchecked Sendable {
        let handler: CodexReviewMCPHTTPHandler
        let context: ChannelHandlerContext

        func writeAndFlush(
            _ part: HTTPServerResponsePart,
            promise: EventLoopPromise<Void>
        ) {
            context.writeAndFlush(handler.wrapOutboundOut(part), promise: promise)
        }

        func writeBody(
            _ data: Data,
            promise: EventLoopPromise<Void>
        ) {
            var buffer = context.channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            context.writeAndFlush(handler.wrapOutboundOut(.body(.byteBuffer(buffer))), promise: promise)
        }
    }

    private struct RequestState {
        let bodyReceipt: RequestBodyReceipt
        let operation: MCPHTTPNetworkResourceOwner.RequestOperation
        let isSubscription: Bool
    }

    private let server: CodexReviewMCPHTTPServer
    private let connection: MCPHTTPNetworkResourceOwner.Connection
    private let input: MCPHTTPReadAhead
    private let maximumRequestBodyBytes: Int
    private let responseBackpressureProbe: MCPHTTPResponseBackpressureProbe
    private var requestState: RequestState?

    init(
        server: CodexReviewMCPHTTPServer,
        connection: MCPHTTPNetworkResourceOwner.Connection,
        input: MCPHTTPReadAhead,
        maximumRequestBodyBytes: Int,
        responseBackpressureProbe: MCPHTTPResponseBackpressureProbe
    ) {
        self.server = server
        self.connection = connection
        self.input = input
        self.maximumRequestBodyBytes = maximumRequestBodyBytes
        self.responseBackpressureProbe = responseBackpressureProbe
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            receiveRequestHead(head, context: context)
        case .body(let buffer):
            if requestState?.bodyReceipt.receive(buffer) == true {
                connection.closeAdmission()
                requestState?.bodyReceipt.reject(.payloadTooLarge)
            }
        case .end:
            guard let request = requestState else { return }
            requestState = nil
            // Input may close immediately after the body, before the request task resumes.
            if !request.isSubscription, !request.operation.promoteToFiniteResponse() {
                request.bodyReceipt.reject(.cancelled)
                return
            }
            request.bodyReceipt.finish()
            do {
                try input.didDeliverRequest(request.operation, context: context)
            } catch {
                errorCaught(context: context, error: error)
            }
        }
    }

    private func receiveRequestHead(
        _ head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) {
        let expectation = requestExpectation(for: head)
        let contentLengthExceedsLimit = contentLengthExceedsLimit(head)
        let rejection: RequestBodyResult?
        if contentLengthExceedsLimit {
            rejection = .payloadTooLarge
        } else if expectation == .unsupported {
            rejection = .expectationFailed
        } else {
            rejection = nil
        }
        let shouldSendContinue = expectation == .continueRequest && rejection == nil
        let finalForConnection = head.isKeepAlive == false || rejection != nil
        guard let admittedRequest = connection.admitRequest(
            finalForConnection: finalForConnection
        ) else {
            context.close(promise: nil)
            return
        }

        let bodyReceipt = RequestBodyReceipt(maximumByteCount: maximumRequestBodyBytes)
        let method = head.headers.first(name: HTTPHeaderName.mcpMethod)?.trimmingCharacters(in: .whitespaces)
        requestState = .init(
            bodyReceipt: bodyReceipt,
            operation: admittedRequest.operation,
            isSubscription: method == OpenSubscriptionStream.name
        )
        nonisolated(unsafe) let context = context
        let task = Task { [self] in
            defer {
                bodyReceipt.reject(.cancelled)
                admittedRequest.lease.acknowledgeCompletion()
            }
            guard await admittedRequest.lease.waitUntilStartIsAllowed() else {
                return
            }
            guard admittedRequest.operation.beginResponse() else {
                return
            }
            if shouldSendContinue {
                do {
                    let responseHead = HTTPResponseHead(version: head.version, status: .continue)
                    try await writeResponsePart(
                        .head(responseHead),
                        context: context,
                        eventLoop: context.eventLoop
                    )
                } catch {
                    connection.transportFailed(error.localizedDescription)
                    return
                }
            }
            let bodyResult = await bodyReceipt.waitForResult()
            guard Task.isCancelled == false else {
                return
            }
            switch bodyResult {
            case .body(let body):
                await handleRequest(
                    head: head,
                    body: body,
                    operation: admittedRequest.operation,
                    context: context
                )
            case .payloadTooLarge:
                await writeRequestRejection(
                    status: .payloadTooLarge,
                    version: head.version,
                    operation: admittedRequest.operation,
                    context: context
                )
            case .expectationFailed:
                await writeRequestRejection(
                    status: .expectationFailed,
                    version: head.version,
                    operation: admittedRequest.operation,
                    context: context
                )
            case .cancelled:
                return
            }
        }
        admittedRequest.lease.install(task)

        if let rejection {
            bodyReceipt.reject(rejection)
        }
    }

    private func contentLengthExceedsLimit(_ head: HTTPRequestHead) -> Bool {
        guard let rawValue = head.headers.first(name: "content-length") else {
            return false
        }
        guard let contentLength = UInt64(rawValue) else {
            return true
        }
        return contentLength > UInt64(maximumRequestBodyBytes)
    }

    private func requestExpectation(for head: HTTPRequestHead) -> RequestExpectation {
        guard head.version.major == 1, head.version.minor >= 1 else {
            return .none
        }
        let values = head.headers[canonicalForm: "expect"]
        guard values.isEmpty == false else {
            return .none
        }
        guard values.count == 1,
              String(values[0]).caseInsensitiveCompare("100-continue") == .orderedSame
        else {
            return .unsupported
        }
        return .continueRequest
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        context.flush()
        context.read()
    }

    func channelInactive(context: ChannelHandlerContext) {
        requestState?.bodyReceipt.reject(.cancelled)
        requestState = nil
        connection.peerClosed()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            requestState?.bodyReceipt.reject(.cancelled)
            requestState = nil
            connection.inputClosed()
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        requestState?.bodyReceipt.reject(.cancelled)
        requestState = nil
        connection.transportFailed(error.localizedDescription)
        context.close(promise: nil)
    }

    // The SDK checks Accept by substring, including media ranges with q=0.
    // Give both its transport and the tool handler the same usable media types.
    private func acceptedResponseTypes(_ headers: HTTPHeaders) -> String {
        func split(_ value: Substring, at delimiter: Character) -> [Substring] {
            var quoted = false
            var escaped = false
            return value.split { character in
                if escaped {
                    escaped = false
                } else if quoted && character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    quoted.toggle()
                } else if !quoted && character == delimiter {
                    return true
                }
                return false
            }
        }
        let ranges = headers[HTTPHeaderName.accept].flatMap { split($0[...], at: ",") }
        return ranges.compactMap { range -> String? in
            let parts = split(range, at: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard let type = parts.first, type == "application/json" || type == "text/event-stream" else {
                return nil
            }
            for parameter in parts.dropFirst() {
                let pair = parameter.split(separator: "=", maxSplits: 1)
                if pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces) == "q",
                   Double(pair[1].trimmingCharacters(in: .whitespaces)) == 0 {
                    return nil
                }
            }
            return type
        }.joined(separator: ", ")
    }

    private func handleRequest(
        head: HTTPRequestHead,
        body: Data?,
        operation: MCPHTTPNetworkResourceOwner.RequestOperation,
        context: ChannelHandlerContext
    ) async {
        let path = String(head.uri.split(separator: "?").first ?? Substring(head.uri))
        var headers = head.headers
        headers.replaceOrAdd(name: HTTPHeaderName.accept, value: acceptedResponseTypes(head.headers))
        headers.replaceOrAdd(
            name: MCPHTTPNetworkResourceOwner.operationTokenHeaderName,
            value: operation.token.headerValue
        )
        let request = HTTPRequest(
            method: head.method.rawValue,
            headerFields: Array(headers),
            body: body,
            path: path
        )
        let response: HTTPResponse
        if await server.endpoint == path {
            response = await server.handleHTTPRequest(request)
        } else {
            response = .error(statusCode: 404, .invalidRequest("Not Found"))
        }
        await writeResponse(
            response,
            version: head.version,
            operation: operation,
            closeAfterResponse: head.isKeepAlive == false,
            context: context
        )
    }

    private func writeRequestRejection(
        status: HTTPResponseStatus,
        version: HTTPVersion,
        operation: MCPHTTPNetworkResourceOwner.RequestOperation,
        context: ChannelHandlerContext
    ) async {
        nonisolated(unsafe) let context = context
        let eventLoop = context.eventLoop
        var head = HTTPResponseHead(version: version, status: status)
        head.headers.add(name: "Content-Length", value: "0")
        head.headers.add(name: "Connection", value: "close")
        do {
            try await writeResponsePart(.head(head), context: context, eventLoop: eventLoop)
            try await writeResponsePart(.end(nil), context: context, eventLoop: eventLoop)
            operation.acknowledgeResponseEnd()
            await connection.closeAfterResponse()
        } catch {
            logger.error("MCP request rejection write failed: \(error.localizedDescription, privacy: .public)")
            connection.transportFailed(error.localizedDescription)
        }
    }

    private func writeResponse(
        _ response: HTTPResponse,
        version: HTTPVersion,
        operation: MCPHTTPNetworkResourceOwner.RequestOperation,
        closeAfterResponse: Bool,
        context: ChannelHandlerContext
    ) async {
        let eventLoop = context.eventLoop
        let status = HTTPResponseStatus(statusCode: response.statusCode)
        var head = HTTPResponseHead(version: version, status: status)
        for (name, value) in response.headers {
            head.headers.add(name: name, value: value)
        }
        if closeAfterResponse {
            head.headers.replaceOrAdd(name: "Connection", value: "close")
        }
        switch response.body {
        case .empty, .data:
            head.headers.replaceOrAdd(name: "Content-Length", value: String(response.bodyData?.count ?? 0))
        case .stream:
            break
        }

        do {
            try Task.checkCancellation()
            try await writeResponsePart(.head(head), context: context, eventLoop: eventLoop)
            switch response.body {
            case .empty:
                break
            case .data(let data):
                try await writeResponseBody(data, context: context, eventLoop: eventLoop)
            case .stream(let stream):
                for try await data in stream {
                    try Task.checkCancellation()
#if DEBUG
                    responseBackpressureProbe.recordSourceRead()
                    await responseBackpressureProbe.waitBeforeBodyWriteIfNeeded()
#endif
                    try await writeResponseBody(data, context: context, eventLoop: eventLoop)
                }
            }
            await server.waitBeforeResponseEndWriteForTesting()
            try Task.checkCancellation()
            try await writeResponsePart(.end(nil), context: context, eventLoop: eventLoop)
            await server.waitBeforeWriterFinalizationForTesting()
            operation.acknowledgeResponseEnd()
            if closeAfterResponse {
                await connection.closeAfterResponse()
            }
            await server.waitAfterResponseEndAcknowledgementForTesting()
        } catch is CancellationError where Task.isCancelled {
            await server.waitBeforeWriterFinalizationForTesting()
        } catch {
            logger.error("MCP HTTP response failed: \(error.localizedDescription, privacy: .public)")
            connection.transportFailed(error.localizedDescription)
            await server.waitBeforeWriterFinalizationForTesting()
        }
        await server.waitAfterWriterCompletionForTesting()
    }

    private func writeResponsePart(
        _ part: HTTPServerResponsePart,
        context: ChannelHandlerContext,
        eventLoop: any EventLoop
    ) async throws {
        let writer = ResponsePartWriter(handler: self, context: context)
        let promise = eventLoop.makePromise(of: Void.self)
        eventLoop.execute {
            writer.writeAndFlush(part, promise: promise)
        }
        try await promise.futureResult.get()
    }

    private func writeResponseBody(
        _ data: Data,
        context: ChannelHandlerContext,
        eventLoop: any EventLoop
    ) async throws {
        let writer = ResponsePartWriter(handler: self, context: context)
        let promise = eventLoop.makePromise(of: Void.self)
        eventLoop.execute {
            writer.writeBody(data, promise: promise)
        }
        try await promise.futureResult.get()
    }
}
