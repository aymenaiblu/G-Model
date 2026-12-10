import Foundation

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

enum GModelError: LocalizedError {
    case toolMissing(String)
    case stepFailed(String, Int32, String)
    case cancelled
    case noImages
    case noModel(String)
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .toolMissing(let t): return "\(t) was not found. Set its location in G-Model › Settings."
        case .stepFailed(let s, let code, let tail): return "\(s) failed (exit code \(code)).\n\(tail)"
        case .cancelled: return "Cancelled."
        case .noImages: return "No JPEG, PNG, TIFF or HEIC images were found in that folder."
        case .noModel(let s): return s
        case .unsupported(let s): return s
        }
    }
}

/// External command-line tools G-Model drives. Located automatically, or set by hand in Settings.
enum Tool: String, CaseIterable, Identifiable {
    case colmap
    case interfaceCOLMAP = "InterfaceCOLMAP"
    case densify = "DensifyPointCloud"
    case reconstructMesh = "ReconstructMesh"
    case refineMesh = "RefineMesh"
    case textureMesh = "TextureMesh"

    var id: String { rawValue }
    var package: String { self == .colmap ? "COLMAP" : "OpenMVS" }
}

enum ToolLocator {
    private static func key(_ t: Tool) -> String { "toolPath.\(t.rawValue)" }

    static func override(_ t: Tool) -> URL? {
        guard let p = UserDefaults.standard.string(forKey: key(t)), !p.isEmpty else { return nil }
        return URL(fileURLWithPath: p)
    }

    static func setOverride(_ t: Tool, _ url: URL?) {
        UserDefaults.standard.set(url?.path, forKey: key(t))
    }

    static func isExecutable(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && !dir.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// Search order: user setting → login-shell PATH → common build/install folders → Spotlight.
    static func locate(_ t: Tool) -> URL? {
        if let o = override(t), isExecutable(o) { return o }
        if let p = shellWhich(t.rawValue) { return p }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/local/bin/OpenMVS", "/opt/homebrew/bin/OpenMVS",
            "/usr/local/opt/openmvs/bin", "\(home)/openMVS_build/bin", "\(home)/openMVS/make/bin",
            "\(home)/openMVS/build/bin", "\(home)/OpenMVS/build/bin", "\(home)/openMVS_build/bin/x64/Release",
            "\(home)/colmap/build/src/colmap/exe", "\(home)/colmap/build/src/exe", "\(home)/colmap/build/bin",
            "/Applications/COLMAP.app/Contents/MacOS"
        ]
        for d in dirs {
            let u = URL(fileURLWithPath: d).appendingPathComponent(t.rawValue)
            if isExecutable(u) { return u }
        }
        return spotlight(t.rawValue)
    }

    private static func shellWhich(_ name: String) -> URL? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard p.terminationStatus == 0, out.hasPrefix("/") else { return nil }
        let u = URL(fileURLWithPath: out.components(separatedBy: "\n").last ?? out)
        return isExecutable(u) ? u : nil
    }

    private static func spotlight(_ name: String) -> URL? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        p.arguments = ["kMDItemFSName == '\(name)'"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") {
            let u = URL(fileURLWithPath: String(line))
            if isExecutable(u) { return u }
        }
        return nil
    }
}

/// Runs a command-line tool, streaming its output line by line.
final class ProcessRunner: @unchecked Sendable {
    struct Result {
        let status: Int32
        let output: String
        let seconds: Double
    }

    private let lock = NSLock()
    private var buffer = Data()
    private var captured = ""

    static func run(_ exe: URL, _ args: [String], cwd: URL?, cancel: CancelFlag,
                    log: @escaping @Sendable (String) -> Void) async throws -> Result {
        try await ProcessRunner().go(exe, args, cwd: cwd, cancel: cancel, log: log)
    }

    private func go(_ exe: URL, _ args: [String], cwd: URL?, cancel: CancelFlag,
                    log: @escaping @Sendable (String) -> Void) async throws -> Result {
        let started = Date()
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        var env = ProcessInfo.processInfo.environment
        let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = (env["PATH"].map { "\($0):" } ?? "") + extra
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        log("$ \(exe.lastPathComponent) \(args.joined(separator: " "))")
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.consume(d, log: log)
        }
        let status: Int32 = try await withCheckedThrowingContinuation { cont in
            p.terminationHandler = { proc in cont.resume(returning: proc.terminationStatus) }
            do {
                try p.run()
            } catch {
                p.terminationHandler = nil
                cont.resume(throwing: error)
                return
            }
            Task.detached {
                while p.isRunning {
                    if cancel.isCancelled { p.terminate(); break }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
        }
        pipe.fileHandleForReading.readabilityHandler = nil
        let rest = pipe.fileHandleForReading.readDataToEndOfFile()
        if !rest.isEmpty { consume(rest, log: log) }
        flush(log: log)
        if cancel.isCancelled { throw GModelError.cancelled }
        lock.lock(); let out = captured; lock.unlock()
        return Result(status: status, output: out, seconds: Date().timeIntervalSince(started))
    }

    private func consume(_ d: Data, log: (String) -> Void) {
        lock.lock()
        buffer.append(d)
        var lines: [String] = []
        while let nl = buffer.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            if !line.isEmpty { lines.append(line) }
        }
        for l in lines { captured += l + "\n" }
        if captured.count > 400_000 { captured = String(captured.suffix(200_000)) }
        lock.unlock()
        for l in lines { log(l) }
    }

    private func flush(log: (String) -> Void) {
        lock.lock()
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll()
        if !line.isEmpty { captured += line + "\n" }
        lock.unlock()
        if !line.isEmpty { log(line) }
    }
}
