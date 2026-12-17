import AppKit
import Security

/// Keeps a published copy up to date from a file server (`publish.sh` puts builds there).
///
/// The server is plain HTTP, so nothing it says is trusted: a download is installed only
/// if it is this app, a later build, and signed by our team. Copies that are not signed by
/// our team themselves (ad-hoc builds, `swift run`) never update.
@MainActor
final class Updater: ObservableObject {
    /// Keep in step with `requirement` in publish.sh.
    nonisolated private static let requirement =
        "anchor apple generic and identifier \"local.codex.keepawakelock\" and certificate leaf[subject.OU] = \"92A47M48SN\""
    private static let defaultServer = "http://192.168.200.32:8080/"
    private static let automaticKey = "updatesAutomatic"

    let isAvailable = Updater.isSignedByUs(Bundle.main.bundleURL)

    @Published var isAutomatic = UserDefaults.standard.object(forKey: automaticKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(isAutomatic, forKey: Self.automaticKey) }
    }
    @Published private(set) var isChecking = false
    @Published private(set) var status: String?

    /// False while replacing the app would be disruptive; call `installIfReady` afterwards.
    var canRelaunch: () -> Bool = { true }
    var willRelaunch: () -> Void = {}
    private var staged: URL?
    private var lastCheckFailed = false

    func start() {
        guard isAvailable else { return }
        Task {
            try? await Task.sleep(for: .seconds(30))
            while true {
                if isAutomatic { await check() }
                // Sooner after a failure: the first check fails while macOS is still asking
                // for the Local Network permission.
                try? await Task.sleep(for: .seconds(lastCheckFailed ? 1800 : 6 * 3600))
            }
        }
    }

    func check() async {
        guard isAvailable, !isChecking, staged == nil else { return }
        isChecking = true
        lastCheckFailed = false
        defer { isChecking = false }
        do {
            let app = Bundle.main.bundleURL
            guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
                throw UpdateError("move the app to Applications first")
            }
            // Another server, for testing: `-updateServer http://localhost:8000/`.
            let server = UserDefaults.standard.string(forKey: "updateServer") ?? Self.defaultServer
            guard let folder = URL(string: server) else { throw UpdateError("bad server address") }
            let request = URLRequest(url: folder, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            let (page, response) = try await URLSession.shared.data(for: request)
            try Self.requireOK(response)
            let current = Int(AppInfo.build) ?? 0
            guard let newest = Self.newest(in: String(decoding: page, as: UTF8.self)), newest.build > current else {
                status = "Up to date"
                appLog.info("update: build \(current, privacy: .public) is the latest")
                return
            }
            status = "Downloading update…"
            staged = try await Self.download(folder.appendingPathComponent(newest.name), build: newest.build, replacing: app)
            status = "Update ready"
            appLog.info("update: build \(newest.build, privacy: .public) ready")
            installIfReady()
        } catch {
            lastCheckFailed = true
            // How macOS reports a missing Local Network permission.
            let blocked = (error as? URLError)?.code == .notConnectedToInternet
            status = blocked
                ? "Can't reach update server: allow Local Network in Privacy & Security"
                : "Update failed: \(error.localizedDescription)"
            appLog.error("update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Puts a downloaded update in this app's place and reopens it.
    func installIfReady() {
        guard let update = staged, canRelaunch() else { return }
        staged = nil
        let app = Bundle.main.bundleURL
        do {
            _ = try FileManager.default.replaceItemAt(app, withItemAt: update)
            try? FileManager.default.removeItem(at: update.deletingLastPathComponent())
            // Outlives this process and opens the new copy once it has quit.
            let reopen = Process()
            reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
            reopen.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec open "$2""#,
                                "update", String(getpid()), app.path]
            try reopen.run()
            willRelaunch()
            NSApp.terminate(nil)
        } catch {
            status = "Update failed: \(error.localizedDescription)"
            appLog.error("update not installed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The highest build among the KeepAwakeLock-<version>-<build>.zip links in a folder listing.
    nonisolated private static func newest(in page: String) -> (name: String, build: Int)? {
        page.matches(of: #/href="(KeepAwakeLock-[0-9.]+-([0-9]+)\.zip)"/#)
            .compactMap { match in Int(match.output.2).map { (name: String(match.output.1), build: $0) } }
            .max { $0.build < $1.build }
    }

    /// Downloads, unpacks and verifies an update, on the same volume as the app it replaces.
    nonisolated private static func download(_ url: URL, build: Int, replacing app: URL) async throws -> URL {
        let (zip, response) = try await URLSession.shared.download(from: url)
        defer { try? FileManager.default.removeItem(at: zip) }
        try requireOK(response)
        let folder = try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        do {
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", zip.path, folder.path]
            unzip.standardError = FileHandle.nullDevice
            try unzip.run()
            unzip.waitUntilExit()
            guard unzip.terminationStatus == 0 else { throw UpdateError("the download is damaged") }

            let update = folder.appendingPathComponent("KeepAwakeLock.app")
            guard isSignedByUs(update) else { throw UpdateError("the download is not signed by its developer") }
            // Read after the signature check, which covers it. An old build under a newer
            // name must not get in.
            let info = NSDictionary(contentsOf: update.appendingPathComponent("Contents/Info.plist"))
            guard info?["CFBundleVersion"] as? String == String(build) else {
                throw UpdateError("the download is a different build")
            }
            return update
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    nonisolated private static func isSignedByUs(_ app: URL) -> Bool {
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess
    }

    nonisolated private static func requireOK(_ response: URLResponse) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("the server returned an error") }
    }
}

private struct UpdateError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
