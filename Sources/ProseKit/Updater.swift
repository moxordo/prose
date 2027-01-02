#if canImport(AppKit)
import AppKit

/// One-click updates. Runs the same `install.sh` that installed Prose, which the
/// app carries in its Resources.
public enum Updater {
    static let releases = URL(string: "https://github.com/moxordo/prose/releases/latest")!

    /// The newest released version, such as "0.4.0". Reads only where the
    /// "latest" link points. Sends nothing about this Mac.
    static func latest() async throws -> String {
        var request = URLRequest(url: releases, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let tag = response.url?.lastPathComponent, tag.hasPrefix("v"), parts(tag) != nil else { throw URLError(.badServerResponse) }
        return String(tag.dropFirst())
    }

    static func parts(_ version: String) -> [Int]? {
        let p = version.drop { $0 == "v" }.split(separator: ".").map { Int($0) }
        return p.count == 3 && !p.contains(nil) ? p.compactMap { $0 } : nil
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let a = parts(a), let b = parts(b) else { return false }
        return b.lexicographicallyPrecedes(a)
    }

    /// Downloads and installs the latest release. On success the script replaces
    /// this app and starts the new one, so `failed` runs only when it did not.
    @MainActor
    static func install(failed: @escaping @MainActor (String) -> Void) {
        do {
            guard let script = Bundle.main.url(forResource: "install", withExtension: "sh") else {
                throw RewriteError.api("This copy of Prose has no installer. Run the install command from the README.")
            }
            // A copy, because the script deletes the app that holds it.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prose-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appendingPathComponent("install.sh"), log = dir.appendingPathComponent("update.log")
            try FileManager.default.copyItem(at: script, to: copy)
            try Data().write(to: log)
            let out = try FileHandle(forWritingTo: log)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = [copy.path]
            var env = ProcessInfo.processInfo.environment
            env["PROSE_UPDATE"] = "1"
            process.environment = env
            process.currentDirectoryURL = dir
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = out
            process.standardError = out
            process.terminationHandler = { p in
                guard p.terminationStatus != 0 else { return }
                let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
                let reason = lines.last { $0.contains("error:") }?.components(separatedBy: "error:").last ?? "See \(log.path)"
                let text = reason.replacingOccurrences(of: "\u{1B}[0m", with: "").trimmingCharacters(in: .whitespaces)
                Log.write("update FAILED — \(text)")
                Task { @MainActor in failed(text) }
            }
            try process.run()
            Log.write("update started")
        } catch {
            failed(error.localizedDescription)
        }
    }
}
#endif
