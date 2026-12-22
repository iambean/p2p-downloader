import Foundation

/// The Finder environment may not have Homebrew on PATH, and /usr/bin/python3
/// can be an executable Apple developer-tools stub rather than a usable interpreter.
public enum PythonRuntime {
    public static let path: String? = resolve(candidates: candidates()) { candidate in
        guard FileManager.default.isExecutableFile(atPath: candidate) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: candidate)
        process.arguments = ["-I", "-S", "-c", "import sys; sys.exit(sys.version_info < (3, 10))"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return false }
        guard finished.wait(timeout: .now() + .seconds(2)) == .success else {
            if process.isRunning { process.terminate() }
            return false
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    static func resolve(candidates: [String], usable: (String) -> Bool) -> String? {
        var seen = Set<String>()
        return candidates.first { $0.hasPrefix("/") && seen.insert($0).inserted && usable($0) }
    }

    static func candidates(
        override: String? = ProcessInfo.processInfo.environment["MORA_FRAME_PYTHON"],
        roots: [String] = ["/opt/homebrew/bin", "/usr/local/bin",
                           FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path],
        list: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
    ) -> [String] {
        let versioned = roots.flatMap { root in
            list(root).compactMap { name -> (Int, String)? in
                guard name.hasPrefix("python3."), let minor = Int(name.dropFirst("python3.".count)),
                      minor >= 10, name == "python3.\(minor)" else { return nil }
                return (minor, root + "/" + name)
            }.sorted { $0.0 > $1.0 }.map(\.1)
        }
        return [override].compactMap { $0 } + roots.map { $0 + "/python3" } + versioned + ["/usr/bin/python3"]
    }
}
