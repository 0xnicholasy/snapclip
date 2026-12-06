import Foundation
import Testing
@testable import SnapClipCore

final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

struct Fixture {
    let dir: URL
    let clock = TestClock()
    let trashed = TrashLog()
    let store: TrackerStore

    final class TrashLog { var urls: [URL] = [] }

    init() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapclip-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let clock = self.clock
        let log = self.trashed
        store = TrackerStore(
            storeURL: dir.appendingPathComponent("state/tracked.json"),
            now: { clock.now },
            trash: { log.urls.append($0) })
    }

    @discardableResult
    func makeFile(_ name: String) throws -> String {
        let path = dir.appendingPathComponent(name).path
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        return path
    }
}

private func setScreenCaptureXattr(_ path: String) throws {
    let value: [UInt8] = [1]
    let result = setxattr(path, SnapClipConstants.screenCaptureXattr, value, value.count, 0, 0)
    try #require(result == 0, "setxattr failed for \(path)")
}

@Suite struct RetentionTests {
    @Test func sixthScreenshotTrashesOldest() throws {
        let f = try Fixture()
        var paths: [String] = []
        for i in 1...6 {
            paths.append(try f.makeFile("s\(i).png"))
            f.store.add(path: paths[i - 1])
            f.clock.advance(1)
        }
        #expect(f.trashed.urls.map(\.path) == [paths[0]])
        #expect(f.store.items.count == 5)
    }

    @Test func expiresAfterFiveMinutes() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        f.clock.advance(299)
        f.store.sweep()
        #expect(f.trashed.urls.isEmpty)
        f.clock.advance(1)
        f.store.sweep()
        #expect(f.trashed.urls.map(\.path) == [path])
        #expect(f.store.items.isEmpty)
    }

    @Test func keptFileIsNeverTrashedOrTrackedAgain() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        let identity = try #require(FileIdentity.at(path: path))
        // Evict the identity from `seen` so only keep() can put it back.
        for n in 0..<SnapClipConstants.maxSeen {
            f.store.markSeen(FileIdentity(inode: UInt64.max - UInt64(n), device: UInt64.max))
        }
        #expect(!f.store.seenIdentities.contains(identity))
        f.store.keep(path: path)
        #expect(f.store.items.isEmpty)
        f.clock.advance(400)
        f.store.sweep()
        #expect(f.trashed.urls.isEmpty)
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(f.store.seenIdentities.contains(identity))
        let reloaded = TrackerStore(storeURL: f.dir.appendingPathComponent("state/tracked.json"))
        #expect(reloaded.items.isEmpty)
        #expect(reloaded.seenIdentities.contains(identity))
    }

    @Test func trashNowTrashesImmediatelyAndPersists() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        #expect(f.store.trashNow(path: path))
        #expect(f.trashed.urls.map(\.path) == [path])
        #expect(f.store.items.isEmpty)
        let reloaded = TrackerStore(storeURL: f.dir.appendingPathComponent("state/tracked.json"))
        #expect(reloaded.items.isEmpty)
        #expect(!f.store.trashNow(path: path))
    }

    @Test func movedFileIsNotTrashedAndIsUntracked() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        let elsewhere = f.dir.appendingPathComponent("keep", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            atPath: path, toPath: elsewhere.appendingPathComponent("a.png").path)
        f.clock.advance(400)
        f.store.sweep()
        #expect(f.trashed.urls.isEmpty)
        #expect(f.store.items.isEmpty)
    }

    @Test func renamedFileIsNotTrashed() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        try FileManager.default.moveItem(atPath: path, toPath: f.dir.appendingPathComponent("renamed.png").path)
        f.clock.advance(400)
        f.store.sweep()
        #expect(f.trashed.urls.isEmpty)
        #expect(f.store.items.isEmpty)
    }

    @Test func samePathDifferentInodeIsNotTrashed() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        // Keep the original inode alive elsewhere so the new file cannot reuse it.
        try FileManager.default.moveItem(atPath: path, toPath: f.dir.appendingPathComponent("orig.png").path)
        try f.makeFile("a.png")
        f.clock.advance(400)
        f.store.sweep()
        #expect(f.trashed.urls.isEmpty)
        #expect(f.store.items.isEmpty)
    }
}

@Suite struct LoginItemTests {
    @Test func cellarPathIsRewrittenToOpt() {
        let stable = LoginItem.stableAppPath(
            bundlePath: "/opt/homebrew/Cellar/snapclip/0.1.0/SnapClip.app")
        #expect(stable == "/opt/homebrew/opt/snapclip/SnapClip.app")
        #expect(LoginItem.stableAppPath(bundlePath: "/Applications/SnapClip.app") == "/Applications/SnapClip.app")
    }
}

@Suite struct DetectorTests {
    @Test func xattrDetection() throws {
        let f = try Fixture()
        let marked = try f.makeFile("marked.png")
        let plain = try f.makeFile("plain.png")
        try setScreenCaptureXattr(marked)
        #expect(ScreenshotDetector.isScreenCapture(path: marked))
        #expect(!ScreenshotDetector.isScreenCapture(path: plain))
    }
}

@Suite struct PolicyTests {
    private func accepts(_ f: Fixture, _ path: String, seen: Set<FileIdentity> = [], folder: URL? = nil) -> Bool {
        ScreenshotPolicy.shouldTrack(
            path: path, watchedFolder: folder ?? f.dir, seen: seen, now: Date())
    }

    @Test func freshScreenshotIsAccepted() throws {
        let f = try Fixture()
        let path = try f.makeFile("shot.png")
        try setScreenCaptureXattr(path)
        #expect(accepts(f, path))
    }

    @Test func imageWithoutXattrIsRejected() throws {
        let f = try Fixture()
        let path = try f.makeFile("plain.png")
        #expect(!accepts(f, path))
    }

    @Test func movieWithXattrIsRejected() throws {
        let f = try Fixture()
        let path = try f.makeFile("recording.mov")
        try setScreenCaptureXattr(path)
        #expect(!accepts(f, path))
    }

    @Test func fileOlderThanRecentWindowIsRejected() throws {
        let f = try Fixture()
        let path = try f.makeFile("old.png")
        try setScreenCaptureXattr(path)
        let later = Date().addingTimeInterval(SnapClipConstants.recentWindow + 5)
        #expect(!ScreenshotPolicy.shouldTrack(path: path, watchedFolder: f.dir, seen: [], now: later))
    }

    @Test func renamedTrackedFileIsNotTrackedAgain() throws {
        let f = try Fixture()
        let path = try f.makeFile("shot.png")
        try setScreenCaptureXattr(path)
        f.store.add(path: path)
        let renamed = f.dir.appendingPathComponent("kept.png").path
        try FileManager.default.moveItem(atPath: path, toPath: renamed)
        #expect(accepts(f, renamed), "without the seen set the renamed file looks like a new screenshot")
        #expect(!accepts(f, renamed, seen: f.store.seenIdentities))
    }

    @Test func markedSeenFileIsNotTrackedAfterRename() throws {
        let f = try Fixture()
        let path = try f.makeFile("shot.png")
        try setScreenCaptureXattr(path)
        #expect(accepts(f, path), "an eligible screenshot is accepted before it is marked")
        f.store.markSeen(try #require(FileIdentity.at(path: path)))
        let renamed = f.dir.appendingPathComponent("kept.png").path
        try FileManager.default.moveItem(atPath: path, toPath: renamed)
        #expect(!accepts(f, renamed, seen: f.store.seenIdentities))
        #expect(f.store.items.isEmpty)
    }

    @Test func seenFileMovedIntoFolderIsNotTrackedAgain() throws {
        let f = try Fixture()
        let elsewhere = f.dir.appendingPathComponent("elsewhere", isDirectory: true)
        let watched = f.dir.appendingPathComponent("watched", isDirectory: true)
        for dir in [elsewhere, watched] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let original = elsewhere.appendingPathComponent("shot.png").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: original))
        try setScreenCaptureXattr(original)
        f.store.add(path: original)
        let dropped = watched.appendingPathComponent("shot.png").path
        try FileManager.default.moveItem(atPath: original, toPath: dropped)
        #expect(accepts(f, dropped, folder: watched))
        #expect(!accepts(f, dropped, seen: f.store.seenIdentities, folder: watched))
    }

    @Test func symlinkedWatchedFolderStillMatches() throws {
        let f = try Fixture()
        let path = try f.makeFile("shot.png")
        try setScreenCaptureXattr(path)
        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapclip-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.dir)
        #expect(accepts(f, path, folder: link))
    }
}

@Suite struct PersistenceTests {
    @Test func seenIdentitiesSurviveReload() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        let identity = try #require(FileIdentity.at(path: path))
        let reloaded = TrackerStore(
            storeURL: f.dir.appendingPathComponent("state/tracked.json"), now: { f.clock.now },
            trash: { _ in })
        #expect(reloaded.items.map(\.path) == [path])
        #expect(reloaded.seenIdentities == [identity])

        let markedPath = try f.makeFile("b.png")
        let marked = try #require(FileIdentity.at(path: markedPath))
        f.store.markSeen(marked)
        let reloadedAgain = TrackerStore(
            storeURL: f.dir.appendingPathComponent("state/tracked.json"), now: { f.clock.now },
            trash: { _ in })
        #expect(reloadedAgain.seenIdentities == [identity, marked])
        #expect(reloadedAgain.items.map(\.path) == [path])
    }

    @Test func legacyArrayFormatStillDecodes() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        let identity = try #require(FileIdentity.at(path: path))
        let legacy = """
            [{"path":"\(path)","inode":\(identity.inode),"device":\(identity.device),
              "addedAt":"2026-10-07T00:00:00Z"}]
            """
        let url = f.dir.appendingPathComponent("legacy.json")
        try Data(legacy.utf8).write(to: url)
        let store = TrackerStore(storeURL: url, now: { f.clock.now }, trash: { _ in })
        #expect(store.items.map(\.path) == [path])
        #expect(store.seenIdentities == [identity])
    }

    @Test func sweepWithoutChangeDoesNotRewriteFile() throws {
        let f = try Fixture()
        let path = try f.makeFile("a.png")
        f.store.add(path: path)
        let url = f.dir.appendingPathComponent("state/tracked.json")
        try FileManager.default.removeItem(at: url)
        f.store.sweep()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    private func sidecars(in dir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("tracked.json.unreadable-") }
    }

    @Test func unreadableStoreIsPreservedOnceBeforeFirstSave() throws {
        let f = try Fixture()
        let stateDir = f.dir.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let url = stateDir.appendingPathComponent("tracked.json")
        let garbage = Data("not json {{{".utf8)
        try garbage.write(to: url)
        let store = TrackerStore(storeURL: url, now: { f.clock.now }, trash: { _ in })
        #expect(store.loadFailed)
        #expect(store.items.isEmpty)
        #expect(store.seenIdentities.isEmpty)

        store.add(path: try f.makeFile("a.png"))
        let found = try sidecars(in: stateDir)
        #expect(found.count == 1)
        // The suffix is the injected now() as ISO 8601 basic UTC: sorts by time, has no colons.
        #expect(found.first?.lastPathComponent == "tracked.json.unreadable-19700112T134640Z")
        #expect(try Data(contentsOf: #require(found.first)) == garbage)
        let reloaded = TrackerStore(storeURL: url, now: { f.clock.now }, trash: { _ in })
        #expect(reloaded.items.count == 1)

        f.clock.advance(5)
        store.add(path: try f.makeFile("b.png"))
        #expect(try sidecars(in: stateDir).count == 1)
    }

    @Test func freshStoreCreatesNoSidecar() throws {
        let f = try Fixture()
        #expect(!f.store.loadFailed)
        f.store.add(path: try f.makeFile("a.png"))
        #expect(try sidecars(in: f.dir.appendingPathComponent("state")).isEmpty)
    }

    @Test func permissionDeniedStoreIsNotRenamed() throws {
        let f = try Fixture()
        let stateDir = f.dir.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let url = stateDir.appendingPathComponent("tracked.json")
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        let store = TrackerStore(storeURL: url, now: { f.clock.now }, trash: { _ in })
        #expect(!store.loadFailed)
        store.add(path: try f.makeFile("a.png"))
        #expect(try sidecars(in: stateDir).isEmpty)
    }
}

@Suite struct ScreenCaptureSettingsTests {
    @Test func instantCopyTogglesShowThumbnailKey() throws {
        let suite = "snapclip-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ScreenCaptureSettings(defaults: defaults)

        // macOS shows the thumbnail when the key is unset.
        #expect(settings.isThumbnailEnabled)
        #expect(!settings.isInstantCopyEnabled)

        settings.setInstantCopy(true)
        #expect(defaults.object(forKey: "show-thumbnail") as? Bool == false)
        #expect(settings.isInstantCopyEnabled)

        settings.setInstantCopy(false)
        #expect(defaults.object(forKey: "show-thumbnail") as? Bool == true)
        #expect(settings.isThumbnailEnabled)
    }
}

@Suite struct UpdateTests {
    private func release(tag: String, url: String = "https://github.com/0xnicholasy/snapclip/releases/tag/v0.1.2")
        -> Data
    {
        Data(#"{"tag_name":"\#(tag)","html_url":"\#(url)","name":"ignored","draft":false}"#.utf8)
    }

    private func checker(current: String, response: Data) -> UpdateChecker {
        UpdateChecker(currentVersion: current, fetch: { _ in response })
    }

    @Test func versionParseAcceptsPlainAndVPrefixed() throws {
        let v1 = try #require(SemanticVersion("v0.1.2"))
        let v2 = try #require(SemanticVersion("0.1.2"))
        #expect(v1 == v2)
        #expect(v1.description == "0.1.2")
    }

    @Test func versionParseRejectsAnythingElse() {
        for bad in ["0.1", "v1.2.3-beta", "1.2.3.4", "garbage", "", "v", "1..3", "1.2.x", "V1.2.3", "+1.2.3"] {
            #expect(SemanticVersion(bad) == nil, "\(bad) should be rejected")
        }
    }

    @Test func versionCompareIsNumeric() throws {
        let a = try #require(SemanticVersion("0.1.10"))
        let b = try #require(SemanticVersion("0.1.9"))
        #expect(a > b)
        #expect(try #require(SemanticVersion("0.2.0")) > a)
        #expect(try #require(SemanticVersion("1.0.0")) > a)
    }

    @Test func newerTagIsUpdateAvailable() async throws {
        let result = try await checker(current: "0.1.1", response: release(tag: "v0.1.2")).check()
        let expected = ReleaseInfo(
            version: try #require(SemanticVersion("0.1.2")),
            pageURL: try #require(URL(string: "https://github.com/0xnicholasy/snapclip/releases/tag/v0.1.2")))
        #expect(result == .updateAvailable(expected))
    }

    @Test func releasePageURLIsBuiltFromVersionNotPayload() async throws {
        let data = release(tag: "v0.3.4", url: "https://github.com/someone-else/other/releases/tag/v9.9.9")
        let result = try await checker(current: "0.1.1", response: data).check()
        guard case .updateAvailable(let info) = result else { Issue.record("expected update"); return }
        #expect(info.pageURL.absoluteString == "https://github.com/0xnicholasy/snapclip/releases/tag/v0.3.4")
    }

    @Test func sameOrOlderTagIsUpToDate() async throws {
        let same = try await checker(current: "0.1.2", response: release(tag: "v0.1.2")).check()
        #expect(same == .upToDate(current: try #require(SemanticVersion("0.1.2"))))
        let older = try await checker(current: "0.1.2", response: release(tag: "v0.1.1")).check()
        #expect(older == .upToDate(current: try #require(SemanticVersion("0.1.2"))))
    }

    @Test func malformedJsonThrows() async {
        let bad = checker(current: "0.1.1", response: Data("not json".utf8))
        await #expect(throws: UpdateError.malformedResponse) { try await bad.check() }
        let missing = checker(current: "0.1.1", response: Data(#"{"tag_name":"v0.1.2"}"#.utf8))
        await #expect(throws: UpdateError.malformedResponse) { try await missing.check() }
    }

    @Test func unparsableTagOrNonGithubUrlThrows() async {
        let beta = checker(current: "0.1.1", response: release(tag: "v0.2.0-beta"))
        await #expect(throws: UpdateError.unrecognizedTag("v0.2.0-beta")) { try await beta.check() }
        let evil = checker(current: "0.1.1", response: release(tag: "v0.2.0", url: "https://evil.example/x"))
        await #expect(throws: UpdateError.malformedResponse) { try await evil.check() }
    }

    @Test func requestCarriesRequiredHeadersAndTimeout() throws {
        let request = UpdateChecker(currentVersion: "0.1.2", fetch: { _ in Data() }).makeRequest()
        #expect(request.url?.absoluteString == "https://api.github.com/repos/0xnicholasy/snapclip/releases/latest")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "SnapClip/0.1.2")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.timeoutInterval == 15)
    }

    @Test func nextCheckIsDelayedUntil24HoursAfterLast() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateSchedule.delayUntilNextCheck(lastCheck: nil, now: now) == 5)
        #expect(UpdateSchedule.delayUntilNextCheck(lastCheck: now.addingTimeInterval(-3_600), now: now) == 82_800)
        #expect(UpdateSchedule.delayUntilNextCheck(lastCheck: now.addingTimeInterval(-90_000), now: now) == 5)
        #expect(UpdateSchedule.delayUntilNextCheck(lastCheck: now.addingTimeInterval(864_000), now: now) == SnapClipConstants.updateCheckInterval)
    }
}

@Suite struct HomebrewInstallTests {
    @Test func derivesBrewPathFromCellarBundle() throws {
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let install = try #require(
                HomebrewInstall(bundlePath: "\(prefix)/Cellar/snapclip/0.1.1/SnapClip.app"))
            #expect(install.brewPath == "\(prefix)/bin/brew")
            #expect(install.stableAppPath == "\(prefix)/opt/snapclip/SnapClip.app")
            #expect(install.environment["PATH"] == "\(prefix)/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        }
    }

    @Test func nonCellarPathIsNotHomebrew() {
        #expect(HomebrewInstall(bundlePath: "/Users/me/snapclip/build/SnapClip.app") == nil)
        #expect(HomebrewInstall(bundlePath: "/Applications/SnapClip.app") == nil)
        #expect(HomebrewInstall(bundlePath: "/opt/homebrew/Cellar/other/1.0/SnapClip.app") == nil)
    }

    @Test func nonAllowlistedOrEmptyPrefixIsRejected() {
        #expect(HomebrewInstall(bundlePath: "/Cellar/snapclip/0.1.1/SnapClip.app") == nil)
        #expect(HomebrewInstall(bundlePath: "/tmp/evil/Cellar/snapclip/0.1.1/SnapClip.app") == nil)
        #expect(HomebrewInstall(bundlePath: "/Users/me/homebrew/Cellar/snapclip/0.1.1/SnapClip.app") == nil)
        #expect(HomebrewInstall(bundlePath: "/usr/local/Cellar/snapclip/") == nil)
        #expect(HomebrewInstall(bundlePath: "/usr/local/Cellar/snapclip/0.1.1/SnapClip.app") != nil)
    }

    @Test func installedPrefersOptHomebrewWhenBrewAndAppExist() {
        let present: Set<String> = [
            "/opt/homebrew/bin/brew", "/opt/homebrew/opt/snapclip/SnapClip.app",
            "/usr/local/bin/brew", "/usr/local/opt/snapclip/SnapClip.app",
        ]
        #expect(HomebrewInstall.installed(fileExists: { present.contains($0) })?.prefix == "/opt/homebrew")
    }

    @Test func installedFallsBackToUsrLocalWhenOnlyItHasBoth() {
        let present: Set<String> = [
            "/opt/homebrew/bin/brew", "/usr/local/bin/brew", "/usr/local/opt/snapclip/SnapClip.app",
        ]
        #expect(HomebrewInstall.installed(fileExists: { present.contains($0) })?.prefix == "/usr/local")
    }

    @Test func installedIsNilWhenBrewExistsButAppDoesNot() {
        let present: Set<String> = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
        #expect(HomebrewInstall.installed(fileExists: { present.contains($0) }) == nil)
        #expect(HomebrewInstall(prefix: "/tmp/evil") == nil)
    }

    @Test func environmentPassesThroughOnlyAllowlistedVariables() throws {
        let install = try #require(HomebrewInstall(bundlePath: "/opt/homebrew/Cellar/snapclip/0.1.1/SnapClip.app"))
        let env = install.environment(inheriting: [
            "HTTPS_PROXY": "http://proxy:3128", "no_proxy": "localhost", "TMPDIR": "/tmp/x",
            "PATH": "/evil", "DYLD_INSERT_LIBRARIES": "/evil.dylib", "HOMEBREW_NO_AUTO_UPDATE": "0",
        ])
        #expect(env["HTTPS_PROXY"] == "http://proxy:3128")
        #expect(env["no_proxy"] == "localhost")
        #expect(env["TMPDIR"] == "/tmp/x")
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(env["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        #expect(env["HOMEBREW_NO_AUTO_UPDATE"] == "1")
    }
}

@Suite struct UpgradeRunnerTests {
    private final class FakeProcess: UpgradeProcess, @unchecked Sendable {
        enum Behavior { case exits(Int32), ignoresInterrupt, exitsOnInterrupt }
        enum Signal: Equatable { case interrupt, terminate }
        private let behavior: Behavior
        private let lock = NSLock()
        private let exited = DispatchSemaphore(value: 0)
        private var status: Int32 = 0
        private var running = true
        private var received: [Signal] = []
        init(_ behavior: Behavior) { self.behavior = behavior }

        /// Signals in the order the runner sent them.
        var signals: [Signal] { lock.withLock { received } }
        var isRunning: Bool { lock.withLock { running } }
        var terminationStatus: Int32 { lock.withLock { status } }
        func run() throws {}
        func waitUntilExit() {
            if case .exits(let code) = behavior {
                lock.withLock { status = code; running = false }
                return
            }
            // Bounded so a runner that never escalates fails the test instead of hanging it.
            _ = exited.wait(timeout: .now() + 5)
            // The process has exited but waitUntilExit returns late, past the grace period, so only an
            // isRunning check keeps the runner's delayed terminate from signalling an exited process.
            if case .exitsOnInterrupt = behavior { Thread.sleep(forTimeInterval: 0.3) }
        }
        func interrupt() {
            lock.withLock { received.append(.interrupt) }
            if case .exitsOnInterrupt = behavior { finish(status: 130) }
        }
        func terminate() {
            lock.withLock { received.append(.terminate) }
            finish(status: 15)
        }
        private func finish(status newStatus: Int32) {
            lock.withLock { status = newStatus; running = false }
            exited.signal()
        }
    }

    private final class FakeLauncher: UpgradeProcessLauncher, @unchecked Sendable {
        private let lock = NSLock()
        private var behaviors: [FakeProcess.Behavior]
        private var launchedArguments: [[String]] = []
        private var launchedProcesses: [FakeProcess] = []
        init(_ behaviors: [FakeProcess.Behavior]) { self.behaviors = behaviors }

        var launches: [[String]] { lock.withLock { launchedArguments } }
        var processes: [FakeProcess] { lock.withLock { launchedProcesses } }

        func makeProcess(
            executable: URL, arguments: [String], environment: [String: String], log: FileHandle
        ) -> UpgradeProcess {
            lock.withLock {
                let process = FakeProcess(behaviors.isEmpty ? .exits(0) : behaviors.removeFirst())
                launchedArguments.append(arguments)
                launchedProcesses.append(process)
                return process
            }
        }
    }

    private func install() throws -> HomebrewInstall {
        try #require(HomebrewInstall(bundlePath: "/opt/homebrew/Cellar/snapclip/0.1.1/SnapClip.app"))
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("snapclip-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func missingBrewFailsBeforeLaunching() throws {
        let dir = try tempDir()
        let launcher = FakeLauncher([])
        let outcome = UpgradeRunner.run(
            try install(), logURL: dir.appendingPathComponent("update.log"), timeout: 5, grace: 5,
            launcher: launcher, isExecutable: { _ in false })
        #expect(outcome == .failed("Homebrew was not found at /opt/homebrew/bin/brew"))
        #expect(launcher.launches.isEmpty)
    }

    @Test func unwritableLogDirectoryFailsBeforeLaunching() throws {
        let dir = try tempDir()
        let logURL = dir.appendingPathComponent("update.log")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let launcher = FakeLauncher([])
        let outcome = UpgradeRunner.run(
            try install(), logURL: logURL, timeout: 5, grace: 5, launcher: launcher, isExecutable: { _ in true })
        #expect(outcome == .failed("Could not create \(logURL.path)"))
        #expect(launcher.launches.isEmpty)
    }

    @Test func failedUpdateSkipsUpgrade() throws {
        let dir = try tempDir()
        let launcher = FakeLauncher([.exits(1)])
        let outcome = UpgradeRunner.run(
            try install(), logURL: dir.appendingPathComponent("update.log"), timeout: 5, grace: 5,
            launcher: launcher, isExecutable: { _ in true })
        #expect(outcome == .failed("brew update exited with status 1"))
        #expect(launcher.launches == [["update", "--quiet"]])
    }

    @Test func failedUpgradeReportsItsStatus() throws {
        let dir = try tempDir()
        let launcher = FakeLauncher([.exits(0), .exits(1)])
        let logURL = dir.appendingPathComponent("update.log")
        let outcome = UpgradeRunner.run(
            try install(), logURL: logURL, timeout: 5, grace: 5,
            launcher: launcher, isExecutable: { _ in true })
        #expect(outcome == .failed("brew upgrade exited with status 1"))
        #expect(launcher.launches == [["update", "--quiet"], ["upgrade", "snapclip"]])
        let log = try String(contentsOf: logURL, encoding: .utf8)
        #expect(log == "$ brew update --quiet\n$ brew upgrade snapclip\n")
    }

    @Test func brewIgnoringInterruptIsTerminatedAfterGrace() throws {
        let dir = try tempDir()
        let launcher = FakeLauncher([.ignoresInterrupt])
        let outcome = UpgradeRunner.run(
            try install(), logURL: dir.appendingPathComponent("update.log"), timeout: 0.05, grace: 0.05,
            launcher: launcher, isExecutable: { _ in true })
        #expect(outcome == .failed("Update timed out"))
        #expect(launcher.processes.first?.signals == [.interrupt, .terminate])
    }

    @Test func brewExitingOnInterruptIsNotTerminated() throws {
        let dir = try tempDir()
        let launcher = FakeLauncher([.exitsOnInterrupt])
        let outcome = UpgradeRunner.run(
            try install(), logURL: dir.appendingPathComponent("update.log"), timeout: 0.05, grace: 0.1,
            launcher: launcher, isExecutable: { _ in true })
        #expect(outcome == .failed("Update timed out"))
        #expect(launcher.processes.first?.signals == [.interrupt])
    }
}

@MainActor
@Suite struct ScreenshotPipelineTests {
    @MainActor private final class Probe {
        var copies: [URL] = []
        var listed: [URL] = []
        var copyResult = true
        var gates: [CheckedContinuation<Void, Never>] = []
        var identityOverride: FileIdentity?
        var stable = true
        /// Runs inside the injected wait, after the pipeline has started waiting.
        var onWait: (@MainActor () -> Void)?

        /// Waits (bounded) until `count` waits are suspended, then resumes every registered gate.
        func openGates(expecting count: Int = 1) async throws {
            var attempts = 0
            while gates.count < count, attempts < 1_000 {
                attempts += 1
                await Task.yield()
            }
            defer { gates.forEach { $0.resume() } }
            try #require(gates.count >= count, "expected \(count) suspended wait(s), saw \(gates.count)")
        }
    }

    private func makePipeline(_ f: Fixture, _ probe: Probe, names: [String] = [], gated: Bool = false)
        -> ScreenshotPipeline
    {
        ScreenshotPipeline(
            store: f.store, watchedFolder: f.dir,
            waitUntilStable: { _ in
                probe.onWait?()
                if gated { await withCheckedContinuation { probe.gates.append($0) } }
                return probe.stable
            },
            copy: { probe.copies.append($0); return probe.copyResult },
            listFolder: { probe.listed.append($0); return names },
            identityOf: { probe.identityOverride ?? FileIdentity.at(path: $0) },
            now: Date.init)
    }

    private func screenshot(_ f: Fixture, _ name: String) throws -> String {
        let path = try f.makeFile(name)
        try setScreenCaptureXattr(path)
        return path
    }

    private func created(_ path: String) -> ScreenshotPipeline.Event {
        .init(path: path, flags: [.itemIsFile, .itemCreated])
    }

    @Test func failedCopyIsNotTracked() async throws {
        let f = try Fixture()
        let probe = Probe()
        probe.copyResult = false
        let pipeline = makePipeline(f, probe)
        let path = try screenshot(f, "shot.png")
        for task in pipeline.handle([created(path)]) { await task.value }
        #expect(probe.copies.count == 1)
        #expect(!f.store.isTracked(path: path))
    }

    @Test func droppedEventsRescanTheWatchedFolder() async throws {
        for flag: ScreenshotPipeline.EventFlags in [.mustScanSubDirs, .kernelDropped] {
            let f = try Fixture()
            let probe = Probe()
            let path = try screenshot(f, "shot.png")
            let pipeline = makePipeline(f, probe, names: ["shot.png"])
            for task in pipeline.handle([.init(path: f.dir.path, flags: flag)]) { await task.value }
            #expect(probe.listed == [f.dir])
            #expect(f.store.isTracked(path: path))
        }
    }

    @Test func duplicateEventWhileInFlightCopiesOnce() async throws {
        let f = try Fixture()
        let probe = Probe()
        let pipeline = makePipeline(f, probe, gated: true)
        let path = try screenshot(f, "shot.png")
        let first = pipeline.handle([created(path)])
        let second = pipeline.handle([created(path)])
        try #require(first.count == 1)
        try #require(second.isEmpty)
        try await probe.openGates()
        for task in first + second { await task.value }
        #expect(probe.copies.count == 1)
    }

    @Test func identityChangeDuringWaitIsNotAdded() async throws {
        let f = try Fixture()
        let probe = Probe()
        let pipeline = makePipeline(f, probe, gated: true)
        let path = try screenshot(f, "shot.png")
        let original = try #require(FileIdentity.at(path: path))
        probe.onWait = { probe.identityOverride = FileIdentity(inode: 1, device: 1) }
        let tasks = pipeline.handle([created(path)])
        try #require(tasks.count == 1)
        try await probe.openGates()
        for task in tasks { await task.value }
        #expect(probe.copies.isEmpty)
        #expect(!f.store.isTracked(path: path))
        #expect(f.store.seenIdentities.contains(original))
    }

    @Test func renameDuringWaitMarksSeenAndLaterEventIsIgnored() async throws {
        let f = try Fixture()
        let probe = Probe()
        let pipeline = makePipeline(f, probe, gated: true)
        let path = try screenshot(f, "shot.png")
        let original = try #require(FileIdentity.at(path: path))
        let renamed = f.dir.appendingPathComponent("renamed.png").path
        probe.onWait = { try? FileManager.default.moveItem(atPath: path, toPath: renamed) }
        let tasks = pipeline.handle([created(path)])
        try #require(tasks.count == 1)
        try await probe.openGates()
        for task in tasks { await task.value }
        #expect(probe.copies.isEmpty)
        #expect(!f.store.isTracked(path: path))
        #expect(!f.store.isTracked(path: renamed))
        #expect(f.store.seenIdentities.contains(original))
        probe.onWait = nil
        probe.gates.removeAll()
        let later = pipeline.handle([created(renamed)])
        #expect(later.isEmpty)
        if !later.isEmpty { try await probe.openGates() }
        for task in later { await task.value }
        #expect(probe.copies.isEmpty)
        #expect(!f.store.isTracked(path: renamed))
    }

    @Test func timeoutDoesNotMarkSeenAndRetryCopies() async throws {
        let f = try Fixture()
        let probe = Probe()
        var waits = 0
        let pipeline = ScreenshotPipeline(
            store: f.store, watchedFolder: f.dir,
            waitUntilStable: { _ in waits += 1; return waits > 1 },
            copy: { probe.copies.append($0); return true })
        let path = try screenshot(f, "shot.png")
        let original = try #require(FileIdentity.at(path: path))
        for task in pipeline.handle([created(path)]) { await task.value }
        #expect(probe.copies.isEmpty)
        #expect(!f.store.seenIdentities.contains(original))
        for task in pipeline.handle([created(path)]) { await task.value }
        #expect(probe.copies.count == 1)
        #expect(f.store.isTracked(path: path))
    }

    @Test func timeoutWithRenameStillMarksSeen() async throws {
        let f = try Fixture()
        let probe = Probe()
        probe.stable = false
        let pipeline = makePipeline(f, probe)
        let path = try screenshot(f, "shot.png")
        let original = try #require(FileIdentity.at(path: path))
        let renamed = f.dir.appendingPathComponent("renamed.png").path
        probe.onWait = { try? FileManager.default.moveItem(atPath: path, toPath: renamed) }
        for task in pipeline.handle([created(path)]) { await task.value }
        #expect(probe.copies.isEmpty)
        #expect(!f.store.isTracked(path: path))
        #expect(!f.store.isTracked(path: renamed))
        #expect(f.store.seenIdentities.contains(original))
    }
}
