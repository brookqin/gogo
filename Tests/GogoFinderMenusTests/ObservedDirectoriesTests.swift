import AppKit
import Foundation
import Testing
@testable import GogoFinderMenus

private final class FakeDirectoryScope: @unchecked Sendable {
    private let lock = NSLock()
    private var volumes: [URL]?
    private var current: Set<URL>
    private var recordedWrites: [Set<URL>] = []
    private var scheduledItems: [(TimeInterval, DispatchWorkItem)] = []

    init(volumes: [URL]?, current: Set<URL> = []) {
        self.volumes = volumes
        self.current = current
    }

    func setVolumes(_ newVolumes: [URL]?) {
        lock.lock()
        volumes = newVolumes
        lock.unlock()
    }

    func setCurrent(_ newCurrent: Set<URL>) {
        lock.lock()
        current = newCurrent
        lock.unlock()
    }

    func readVolumes() -> [URL]? {
        lock.lock()
        defer { lock.unlock() }
        return volumes
    }

    func readCurrent() -> Set<URL> {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func write(_ directories: Set<URL>) {
        lock.lock()
        current = directories
        recordedWrites.append(directories)
        lock.unlock()
    }

    func recordScheduled(delay: TimeInterval, item: DispatchWorkItem) {
        lock.lock()
        scheduledItems.append((delay, item))
        lock.unlock()
    }

    var writes: [Set<URL>] {
        lock.lock()
        defer { lock.unlock() }
        return recordedWrites
    }

    var scheduled: [(TimeInterval, DispatchWorkItem)] {
        lock.lock()
        defer { lock.unlock() }
        return scheduledItems
    }
}

@Test func canonicalPathUnifiesSymlinksTrailingSlashesAndRepresentations() throws {
    let tempRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("gogo-observed-tests-\(UUID().uuidString)", isDirectory: true)
    let realDir = tempRoot.appendingPathComponent("real", isDirectory: true)
    let symlinkDir = tempRoot.appendingPathComponent("link", isDirectory: true)
    try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }
    try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

    let privateReal = URL(fileURLWithPath: "/private" + realDir.path, isDirectory: false)
    #expect(realDir != privateReal)
    #expect(ObservedDirectories.canonicalPath(for: realDir) == ObservedDirectories.canonicalPath(for: privateReal))
    #expect(ObservedDirectories.canonicalPath(for: symlinkDir) == ObservedDirectories.canonicalPath(for: realDir))

    // Non-existent paths keep their resolved spelling with the trailing slash trimmed.
    let missingName = "gogo-missing-\(UUID().uuidString)"
    let missingTmp = URL(fileURLWithPath: "/tmp/\(missingName)", isDirectory: true)
    #expect(ObservedDirectories.canonicalPath(for: missingTmp) == "/tmp/\(missingName)")

    // Trailing slash, localhost host, dot-dot, spaces, and root representations.
    let trailingSlash = try #require(URL(string: "file:///Volumes/External/"))
    let noTrailingSlash = try #require(URL(string: "file:///Volumes/External"))
    let localhost = try #require(URL(string: "file://localhost/Volumes/External/"))
    let dotDot = URL(fileURLWithPath: "/Volumes/Temp/../External/", isDirectory: true)
    #expect(trailingSlash != noTrailingSlash)
    #expect(ObservedDirectories.canonicalPath(for: trailingSlash) == "/Volumes/External")
    #expect(ObservedDirectories.canonicalPath(for: noTrailingSlash) == "/Volumes/External")
    #expect(ObservedDirectories.canonicalPath(for: localhost) == "/Volumes/External")
    #expect(ObservedDirectories.canonicalPath(for: dotDot) == "/Volumes/External")
    #expect(ObservedDirectories.canonicalPath(for: URL(fileURLWithPath: "/", isDirectory: true)) == "/")
    #expect(ObservedDirectories.canonicalPath(for: URL(fileURLWithPath: "/", isDirectory: false)) == "/")

    let current: Set<URL> = [URL(fileURLWithPath: "/", isDirectory: false), privateReal, trailingSlash]
    let desired: Set<URL> = [ObservedDirectories.rootURL, symlinkDir, noTrailingSlash]
    #expect(current != desired)
    #expect(!ObservedDirectories.shouldUpdate(current: current, desired: desired))
}

@Test func directoriesAlwaysIncludeRootFilterNonFileURLsAndDeduplicateCanonicalPaths() throws {
    #expect(ObservedDirectories.directories(from: []) == [ObservedDirectories.rootURL])

    let tempDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("gogo-dedup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let privateDir = URL(fileURLWithPath: "/private" + tempDir.path, isDirectory: false)
    let remote = try #require(URL(string: "https://example.com/volume"))
    let directories = ObservedDirectories.directories(from: [remote, tempDir, privateDir])

    #expect(directories.count == 2)
    #expect(ObservedDirectories.canonicalPaths(for: directories) == ["/", ObservedDirectories.canonicalPath(for: tempDir)])
}

@Test func workspaceNotificationsOnlyObserveMountAndUnmount() {
    #expect(ObservedDirectories.workspaceNotificationNames == [
        NSWorkspace.didMountNotification,
        NSWorkspace.didUnmountNotification
    ])
    #expect(!ObservedDirectories.workspaceNotificationNames.contains(NSWorkspace.didRenameVolumeNotification))
    #expect(!ObservedDirectories.workspaceNotificationNames.contains(NSWorkspace.didWakeNotification))
    #expect((0.3...1.0).contains(ObservedDirectories.defaultDebounceInterval))
}

@Test func startupSetsDirectoryURLsOnceImmediatelyAndIgnoresRenameAndWake() {
    let center = NotificationCenter()
    let scope = FakeDirectoryScope(volumes: [URL(fileURLWithPath: "/", isDirectory: true)])
    let sync = ObservedDirectorySync(
        notificationCenter: center,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { scope.write($0) },
        schedule: { delay, item in scope.recordScheduled(delay: delay, item: item) }
    )
    defer { sync.stop() }

    sync.start()
    sync.start()
    #expect(scope.writes.count == 1)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/"])

    // Even if volumes change, rename and wake notifications are not observed.
    scope.setVolumes([
        URL(fileURLWithPath: "/", isDirectory: true),
        URL(fileURLWithPath: "/Volumes/USB", isDirectory: true)
    ])
    center.post(name: NSWorkspace.didRenameVolumeNotification, object: nil)
    center.post(name: NSWorkspace.didWakeNotification, object: nil)

    #expect(scope.scheduled.isEmpty)
    #expect(scope.writes.count == 1)
}

@Test func mountAndUnmountNotificationsDebounceAndCoalesceIntoSingleWrite() {
    let center = NotificationCenter()
    let usb = URL(fileURLWithPath: "/Volumes/ExternalSSD", isDirectory: true)
    let scope = FakeDirectoryScope(volumes: [ObservedDirectories.rootURL])
    let sync = ObservedDirectorySync(
        notificationCenter: center,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { scope.write($0) },
        schedule: { delay, item in scope.recordScheduled(delay: delay, item: item) }
    )
    defer { sync.stop() }

    sync.start()
    #expect(scope.writes.count == 1)

    // Burst of mount/unmount events before debounce expires.
    scope.setVolumes([ObservedDirectories.rootURL, usb])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    center.post(name: NSWorkspace.didUnmountNotification, object: nil)
    center.post(name: NSWorkspace.didMountNotification, object: nil)

    let scheduled = scope.scheduled
    #expect(scheduled.count == 4)
    #expect(scheduled.allSatisfy { $0.0 == ObservedDirectories.defaultDebounceInterval })
    #expect(scheduled[0].1.isCancelled)
    #expect(scheduled[1].1.isCancelled)
    #expect(scheduled[2].1.isCancelled)
    #expect(!scheduled[3].1.isCancelled)
    #expect(scope.writes.count == 1)

    // Executing all items (including superseded ones) triggers only one write.
    for (_, item) in scheduled {
        item.perform()
    }
    #expect(scope.writes.count == 2)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/", "/Volumes/ExternalSSD"])

    // Ejecting the volume schedules one debounced refresh and updates back to root.
    scope.setVolumes([ObservedDirectories.rootURL])
    center.post(name: NSWorkspace.didUnmountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 3)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/"])
}

@Test func debouncedRefreshSkipsWriteWhenCanonicalPathsAreUnchanged() throws {
    let center = NotificationCenter()
    let tempDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
        .appendingPathComponent("gogo-unchanged-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let privateDir = URL(fileURLWithPath: "/private" + tempDir.path, isDirectory: false)
    let scope = FakeDirectoryScope(volumes: [ObservedDirectories.rootURL, tempDir])
    let sync = ObservedDirectorySync(
        notificationCenter: center,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { scope.write($0) },
        schedule: { delay, item in scope.recordScheduled(delay: delay, item: item) }
    )
    defer { sync.stop() }

    sync.start()
    #expect(scope.writes.count == 1)

    // Simulate Finder returning a different URL spelling (/private/tmp vs /tmp, no trailing slash).
    scope.setCurrent([URL(fileURLWithPath: "/", isDirectory: false), privateDir])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 1)

    // Simulate a transient mount + unmount before the debounce settles.
    let transient = URL(fileURLWithPath: "/Volumes/Transient", isDirectory: true)
    scope.setVolumes([ObservedDirectories.rootURL, tempDir, transient])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    scope.setVolumes([ObservedDirectories.rootURL, tempDir])
    center.post(name: NSWorkspace.didUnmountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 1)
}

@Test func volumeEnumerationFailurePreservesExistingScopeAndFallsBackAtStartup() {
    let center = NotificationCenter()
    let scope = FakeDirectoryScope(volumes: nil)
    let sync = ObservedDirectorySync(
        notificationCenter: center,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { scope.write($0) },
        schedule: { delay, item in scope.recordScheduled(delay: delay, item: item) }
    )
    defer { sync.stop() }

    // Startup with nil volume enumeration still sets root scope once.
    sync.start()
    #expect(scope.writes.count == 1)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/"])

    // Mount an external drive, then simulate subsequent enumeration failure.
    let usb = URL(fileURLWithPath: "/Volumes/Backup", isDirectory: true)
    scope.setVolumes([ObservedDirectories.rootURL, usb])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 2)

    scope.setVolumes(nil)
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 2)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/", "/Volumes/Backup"])

    // If current scope is unexpectedly empty during enumeration failure, fall back to root.
    scope.setCurrent([])
    center.post(name: NSWorkspace.didUnmountNotification, object: nil)
    scope.scheduled.last?.1.perform()
    #expect(scope.writes.count == 3)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/"])
}

@Test func stopUnregistersObserversAndCancelsPendingDebounce() {
    let center = NotificationCenter()
    let usb = URL(fileURLWithPath: "/Volumes/USB", isDirectory: true)
    let scope = FakeDirectoryScope(volumes: [ObservedDirectories.rootURL])
    let sync = ObservedDirectorySync(
        notificationCenter: center,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { scope.write($0) },
        schedule: { delay, item in scope.recordScheduled(delay: delay, item: item) }
    )

    sync.start()
    scope.setVolumes([ObservedDirectories.rootURL, usb])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    #expect(scope.scheduled.count == 1)

    sync.stop()
    #expect(scope.scheduled[0].1.isCancelled)
    scope.scheduled[0].1.perform()
    #expect(scope.writes.count == 1)

    center.post(name: NSWorkspace.didMountNotification, object: nil)
    #expect(scope.scheduled.count == 1)
    #expect(scope.writes.count == 1)
}

@Test func realQueueDebounceCoalescesRapidMountNotifications() {
    let center = NotificationCenter()
    let usb = URL(fileURLWithPath: "/Volumes/RealQueueDrive", isDirectory: true)
    let scope = FakeDirectoryScope(volumes: [ObservedDirectories.rootURL])
    let queue = DispatchQueue(label: "cn.053x.gogo.tests.observed-directories")
    let updated = DispatchSemaphore(value: 0)

    let sync = ObservedDirectorySync(
        notificationCenter: center,
        debounceInterval: 0.05,
        mountedVolumes: { scope.readVolumes() },
        currentDirectories: { scope.readCurrent() },
        setDirectories: { directories in
            scope.write(directories)
            if scope.writes.count == 2 {
                updated.signal()
            }
        },
        schedule: { delay, item in
            queue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    )
    defer { sync.stop() }

    sync.start()
    #expect(scope.writes.count == 1)

    scope.setVolumes([ObservedDirectories.rootURL, usb])
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    center.post(name: NSWorkspace.didMountNotification, object: nil)
    center.post(name: NSWorkspace.didMountNotification, object: nil)

    let result = updated.wait(timeout: .now() + 2.0)
    #expect(result == .success)
    queue.sync {}
    #expect(scope.writes.count == 2)
    #expect(ObservedDirectories.canonicalPaths(for: scope.readCurrent()) == ["/", "/Volumes/RealQueueDrive"])
}
