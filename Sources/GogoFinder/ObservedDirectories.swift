import AppKit
import Foundation

enum ObservedDirectories {
    static let rootURL = URL(fileURLWithPath: "/", isDirectory: true)
    static let defaultDebounceInterval: TimeInterval = 0.5
    static let workspaceNotificationNames: [NSNotification.Name] = [
        NSWorkspace.didMountNotification,
        NSWorkspace.didUnmountNotification
    ]

    static func canonicalPath(for url: URL) -> String {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }

    static func canonicalPaths(for urls: some Sequence<URL>) -> Set<String> {
        Set(urls.filter(\.isFileURL).map(canonicalPath(for:)))
    }

    static func directories(from mountedVolumes: [URL]) -> Set<URL> {
        var byPath: [String: URL] = [canonicalPath(for: rootURL): rootURL]
        for volume in mountedVolumes where volume.isFileURL {
            let standardized = volume.standardizedFileURL
            let key = canonicalPath(for: standardized)
            if byPath[key] == nil {
                byPath[key] = standardized
            }
        }
        return Set(byPath.values)
    }

    static func shouldUpdate(current: Set<URL>, desired: Set<URL>) -> Bool {
        canonicalPaths(for: current) != canonicalPaths(for: desired)
    }
}

/// Configures FinderSync observed directories once on startup, then debounces
/// volume mount/unmount notifications and writes only when canonical paths change.
final class ObservedDirectorySync: @unchecked Sendable {
    typealias Scheduler = @Sendable (TimeInterval, DispatchWorkItem) -> Void

    private let notificationCenter: NotificationCenter
    private let debounceInterval: TimeInterval
    private let mountedVolumes: @Sendable () -> [URL]?
    private let currentDirectories: @Sendable () -> Set<URL>
    private let setDirectories: @Sendable (Set<URL>) -> Void
    private let schedule: Scheduler

    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []
    private var pendingWorkItem: DispatchWorkItem?
    private var generation: UInt64 = 0
    private var hasStarted = false
    private var isStopped = false

    init(
        notificationCenter: NotificationCenter,
        debounceInterval: TimeInterval = ObservedDirectories.defaultDebounceInterval,
        mountedVolumes: @escaping @Sendable () -> [URL]?,
        currentDirectories: @escaping @Sendable () -> Set<URL>,
        setDirectories: @escaping @Sendable (Set<URL>) -> Void,
        schedule: @escaping Scheduler = { delay, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    ) {
        self.notificationCenter = notificationCenter
        self.debounceInterval = debounceInterval
        self.mountedVolumes = mountedVolumes
        self.currentDirectories = currentDirectories
        self.setDirectories = setDirectories
        self.schedule = schedule
    }

    deinit {
        stop()
    }

    func start() {
        lock.lock()
        guard !hasStarted, !isStopped else {
            lock.unlock()
            return
        }
        hasStarted = true
        lock.unlock()

        apply(isInitial: true)

        let registered = ObservedDirectories.workspaceNotificationNames.map { name in
            notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.scheduleRefresh()
            }
        }

        lock.lock()
        if isStopped {
            lock.unlock()
            for observer in registered {
                notificationCenter.removeObserver(observer)
            }
            return
        }
        observers = registered
        lock.unlock()
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        generation &+= 1
        let workItem = pendingWorkItem
        pendingWorkItem = nil
        let activeObservers = observers
        observers.removeAll()
        lock.unlock()

        workItem?.cancel()
        for observer in activeObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    private func scheduleRefresh() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        let previous = pendingWorkItem
        generation &+= 1
        let scheduledGeneration = generation
        let workItem = DispatchWorkItem { [weak self] in
            self?.performRefresh(generation: scheduledGeneration)
        }
        pendingWorkItem = workItem
        let delay = debounceInterval
        lock.unlock()

        previous?.cancel()
        schedule(delay, workItem)
    }

    private func performRefresh(generation scheduledGeneration: UInt64) {
        lock.lock()
        guard !isStopped, generation == scheduledGeneration else {
            lock.unlock()
            return
        }
        pendingWorkItem = nil
        lock.unlock()

        apply(isInitial: false)
    }

    private func apply(isInitial: Bool) {
        guard let volumes = mountedVolumes() else {
            // Preserve the previous scope if the system cannot enumerate volumes.
            if isInitial || currentDirectories().isEmpty {
                setDirectories([ObservedDirectories.rootURL])
            }
            return
        }
        let desired = ObservedDirectories.directories(from: volumes)
        if isInitial || ObservedDirectories.shouldUpdate(current: currentDirectories(), desired: desired) {
            setDirectories(desired)
        }
    }
}
