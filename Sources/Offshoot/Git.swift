import Foundation

struct GitResult: Sendable {
    let status: Int32
    let output: String
    let error: String

    var ok: Bool { status == 0 }

    /// The first meaningful line the tool printed, for showing in the UI.
    var message: String {
        let text = error.isEmpty ? output : error
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.hasPrefix("fatal: ") || $0.hasPrefix("error: ") ? String($0.dropFirst(7)) : $0 }
            .filter { !$0.isEmpty && !$0.hasPrefix("hint:") }
        return lines.first ?? "exited with status \(status)"
    }
}

enum Git {
    /// GUI apps don't inherit the shell's PATH, so git is called by absolute path.
    static let executable = URL(fileURLWithPath: "/usr/bin/git")

    static func run(_ arguments: [String], in directory: URL, timeout: TimeInterval = 120) async -> GitResult {
        await Command.run(
            executable, arguments, in: directory,
            environment: ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0", "LC_ALL": "C"], timeout: timeout)
    }
}

/// Runs a command-line tool non-interactively with a timeout.
enum Command {
    /// Hooks (husky, lfs) and tools like gh live in Homebrew, which a GUI app's PATH lacks.
    static let searchPath = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// How long output is still read after the tool exits. A background process it started, such
    /// as an ssh connection kept alive by ControlPersist, can hold the output open far longer.
    static let outputGrace: TimeInterval = 2

    /// A tool that ignores the terminate signal at the timeout is killed this much later.
    static let killDelay: TimeInterval = 5

    static func run(
        _ executable: URL, _ arguments: [String], in directory: URL, environment: [String: String] = [:],
        timeout: TimeInterval = 120
    ) async -> GitResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory

        var env = ProcessInfo.processInfo.environment
        env.merge(environment) { _, new in new }
        env["PATH"] = (searchPath + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        process.environment = env
        process.standardInput = FileHandle.nullDevice

        let invocation = Invocation(process, timeout: timeout)
        return await withCheckedContinuation { continuation in
            invocation.start { continuation.resume(returning: $0) }
        }
    }
}

/// One run of a tool. No thread waits for it: output arrives through readability handlers and the
/// exit through the termination handler. Blocking a thread per command exhausted the thread pool
/// when many repositories refreshed at once, and every command then waited forever.
private final class Invocation: @unchecked Sendable {
    private enum Stream { case output, error }

    private let process: Process
    private let timeout: TimeInterval
    private let out = Pipe()
    private let err = Pipe()

    private let lock = NSLock()
    // Guarded by `lock`.
    private var output = Data()
    private var error = Data()
    private var openStreams = 2
    private var exitStatus: Int32?
    private var timedOut = false
    private var completion: (@Sendable (GitResult) -> Void)?
    /// Keeps this invocation alive until it reports its result.
    private var keepAlive: Invocation?

    init(_ process: Process, timeout: TimeInterval) {
        self.process = process
        self.timeout = timeout
        process.standardOutput = out
        process.standardError = err
    }

    func start(_ completion: @escaping @Sendable (GitResult) -> Void) {
        lock.withLock {
            self.completion = completion
            keepAlive = self
        }
        process.terminationHandler = { [weak self] process in self?.exited(process.terminationStatus) }
        do {
            try process.run()
        } catch {
            finish(failure: error.localizedDescription)
            return
        }
        read(out.fileHandleForReading, into: .output)
        read(err.fileHandleForReading, into: .error)
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.expire() }
    }

    private func read(_ handle: FileHandle, into stream: Stream) {
        handle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                let done = lock.withLock {
                    openStreams -= 1
                    return openStreams == 0 && exitStatus != nil
                }
                if done { finish() }
            } else {
                lock.withLock {
                    switch stream {
                    case .output: output.append(data)
                    case .error: error.append(data)
                    }
                }
            }
        }
    }

    private func exited(_ status: Int32) {
        let done = lock.withLock {
            exitStatus = status
            return openStreams == 0
        }
        if done {
            finish()
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + Command.outputGrace) { [weak self] in
                self?.finish()
            }
        }
    }

    private func expire() {
        guard process.isRunning else { return }
        lock.withLock { timedOut = true }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + Command.killDelay) { [weak self] in
            guard let self, lock.withLock({ exitStatus == nil }), process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Reports the result once; later calls do nothing.
    private func finish(failure: String? = nil) {
        let report: (@Sendable (GitResult) -> Void, GitResult)? = lock.withLock {
            guard let completion else { return nil }
            self.completion = nil
            keepAlive = nil
            let status = failure == nil ? exitStatus ?? -1 : -1
            let message =
                failure
                ?? (timedOut && status != 0
                    ? "Timed out after \(Int(timeout)) seconds"
                    : String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            let result = GitResult(status: status, output: String(decoding: output, as: UTF8.self), error: message)
            return (completion, result)
        }
        guard let (completion, result) = report else { return }
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        completion(result)
    }
}
