#if os(iOS)
import BackgroundTasks
import UIKit
import os

@MainActor final class ReaderAppDelegate: NSObject, UIApplicationDelegate {
    private static let prefix = Bundle.main.bundleIdentifier!
    private static let refreshID = prefix + ".refresh"
    private static let maintenanceID = prefix + ".maintenance"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        for identifier in [Self.refreshID, Self.maintenanceID] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
                MainActor.assumeIsolated { Self.run(task) }
            }
        }
        if application.applicationState != .background { LibraryContainer.shared.beginRestore() }
        return true
    }

    static func schedule() {
        submit(refreshID)
        submit(maintenanceID, after: 15 * 60)
    }

    private static func submit(_ identifier: String, after delay: TimeInterval? = nil) {
        let request: BGTaskRequest
        if identifier == refreshID {
            request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        } else {
            request = BGProcessingTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date(timeIntervalSinceNow: delay ?? 6 * 3600)
        }
        do { try BGTaskScheduler.shared.submit(request) }
        catch { Logger().debug("Background scheduling unavailable: \(error.localizedDescription)") }
    }

    private static func run(_ task: BGTask) {
        submit(task.identifier)
        var completed = false
        @MainActor func complete(_ success: Bool) {
            guard !completed else { return }
            completed = true
            task.setTaskCompleted(success: success)
        }
        let work = Task {
            do {
                let worker = try await LibraryContainer.shared.worker()
                try Task.checkCancellation()
                var succeeded = true
                if task.identifier == maintenanceID {
                    try await worker.migrateContent()
                    let unread = try await worker.unreadLinks()
                    await ArticleCacheWarmup.shared.discoverUnread(unread)
                    await ArticleCacheWarmup.shared.runDue()
                    try Task.checkCancellation()
                    if let nextAttempt = await ArticleCacheWarmup.shared.nextAttempt {
                        submit(maintenanceID, after: max(60, nextAttempt.timeIntervalSinceNow))
                    }
                } else {
                    let service = FeedService()
                    let previousIndices = try await worker.snapshot().indexByKey
                    for feed in try await worker.feedSubscriptions() {
                        try Task.checkCancellation()
                        do {
                            let items = try await service.itemsWithRetry(address: feed.address, kind: feed.kind)
                            try Task.checkCancellation()
                            let links = try await worker.importItems(items, subscriptionID: feed.id)
                            if !links.isEmpty {
                                await ArticleCacheWarmup.shared.enqueue(links)
                                submit(maintenanceID, after: 15 * 60)
                            }
                            try await worker.orderNewImports(after: previousIndices)
                        } catch {
                            try Task.checkCancellation()
                            succeeded = false
                        }
                    }
                }
                complete(succeeded && !Task.isCancelled)
            } catch { complete(false) }
        }
        task.expirationHandler = {
            work.cancel()
            Task { @MainActor in complete(false) }
        }
    }
}
#endif
