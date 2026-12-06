import Foundation
import Testing

/// Repository rules the compiler cannot check. They scan the source tree, so `swift test` enforces
/// them locally and in CI.
@Suite struct RepoConventionTests {
    /// Repository root: this file lives at Tests/SnapClipCoreTests/RepoConventionTests.swift.
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let thisFile = URL(fileURLWithPath: #filePath).standardizedFileURL.path

    /// Creating or launching a Foundation `Process`.
    private static let processLaunch = #"\bProcess\s*\(|\bProcess\.(run|launchedProcess)\b"#

    private static func files(under directory: String, extensions: Set<String>) -> [URL] {
        let base = root.appendingPathComponent(directory)
        guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
        else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { extensions.contains($0.pathExtension) }
            .sorted { $0.path < $1.path }
    }

    private static func relative(_ url: URL) -> String {
        String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
    }

    /// `file:line` for every line of `files` that matches `pattern`.
    private static func lines(in files: [URL], matching pattern: String) throws -> [String] {
        let regex = try Regex(pattern)
        var hits: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated() where line.contains(regex)
            {
                hits.append("\(relative(file)):\(index + 1)")
            }
        }
        return hits
    }

    private static func isEmoji(_ scalar: Unicode.Scalar) -> Bool {
        // U+FE0F forces emoji rendering on an otherwise text-style symbol.
        scalar.properties.isEmojiPresentation || scalar.value == 0xFE0F
    }

    @Test func sourceTreeIsFound() {
        // Guards the scans below against passing vacuously on an empty file list.
        #expect(Self.files(under: "Sources/SnapClipCore", extensions: ["swift"]).count > 5)
        #expect(Self.files(under: "Tests", extensions: ["swift"]).contains {
            $0.standardizedFileURL.path == Self.thisFile
        })
    }

    @Test func codeContainsNoEmoji() throws {
        // Emoji in code break on some Linux terminals and toolchains.
        let code =
            Self.files(under: "Sources", extensions: ["swift"])
            + Self.files(under: "Tests", extensions: ["swift"])
            + Self.files(under: "scripts", extensions: ["sh"])
            + Self.files(under: ".github", extensions: ["yml", "yaml"])
            + [Self.root.appendingPathComponent("Package.swift")]
        var hits: [String] = []
        for file in code {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false)
                .enumerated() where line.unicodeScalars.contains(where: Self.isEmoji)
            {
                hits.append("\(Self.relative(file)):\(index + 1)")
            }
        }
        #expect(hits.isEmpty, "Emoji in code: \(hits)")
    }

    @Test func testsNeverLaunchARealProcess() throws {
        // A test must never run a real `brew update` or `brew upgrade`: drive UpgradeRunner through
        // a fake UpgradeProcessLauncher instead.
        let tests = Self.files(under: "Tests", extensions: ["swift"])
            .filter { $0.standardizedFileURL.path != Self.thisFile }
        let hits = try Self.lines(
            in: tests,
            matching: Self.processLaunch + #"|\bSystemUpgradeProcessLauncher\b|\bSystemProcess\b"#)
        #expect(hits.isEmpty, "Tests start a real process: \(hits)")
    }

    @Test func coreLaunchesProcessesOnlyThroughTheUpgradeLauncher() throws {
        // SystemUpgradeProcessLauncher in UpgradeRunner.swift is SnapClipCore's only process seam,
        // so every Core launch can be replaced by the fake launcher in tests.
        let core = Self.files(under: "Sources/SnapClipCore", extensions: ["swift"])
            .filter { $0.lastPathComponent != "UpgradeRunner.swift" }
        let hits = try Self.lines(in: core, matching: Self.processLaunch)
        #expect(hits.isEmpty, "SnapClipCore launches a process outside UpgradeRunner.swift: \(hits)")
    }
}
