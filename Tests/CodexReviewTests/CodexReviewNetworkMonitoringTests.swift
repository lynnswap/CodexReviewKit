import Foundation
import Network
import Testing
import CodexReview

@Suite("System network monitor")
struct CodexReviewNetworkMonitoringTests {
    @Test(.timeLimit(.minutes(1)))
    func firstSnapshotMatchesTheObservedPathStatus() async throws {
        let observedStatus = try #require(await Self.firstObservedPathStatus())
        var snapshots = SystemCodexReviewNetworkMonitor().snapshots().makeAsyncIterator()

        let first = try #require(await snapshots.next())

        #expect((first.status == .satisfied) == (observedStatus == .satisfied))
    }

    private static func firstObservedPathStatus() async -> NWPath.Status? {
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let statuses = AsyncStream<NWPath.Status>(bufferingPolicy: .bufferingOldest(1)) { continuation in
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status)
            }
        }
        monitor.start(queue: DispatchQueue(label: "CodexReviewNetworkMonitoringTests.reference"))
        var iterator = statuses.makeAsyncIterator()
        return await iterator.next()
    }
}
