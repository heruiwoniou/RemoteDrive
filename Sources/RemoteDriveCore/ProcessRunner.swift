import Darwin
import Foundation

public struct ProcessResult: Sendable {
    public let executable: String
    public let arguments: [String]
    public let status: Int32
    public let signaled: Bool
    public let stdout: String
    public let stderr: String

    public var succeeded: Bool {
        !signaled && status == 0
    }

    public var combinedOutput: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

public enum ProcessRunnerError: Error, CustomStringConvertible {
    case launchFailed(executable: String, detail: String)
    case timedOut(executable: String, seconds: TimeInterval, stdout: String, stderr: String)

    public var description: String {
        switch self {
        case .launchFailed(let executable, let detail):
            return "无法启动 \(executable): \(detail)"
        case .timedOut(let executable, let seconds, let stdout, let stderr):
            var message = "\(executable) 在 \(seconds) 秒内没有结束"
            if !stderr.isEmpty { message += "\nstderr: \(stderr)" }
            if !stdout.isEmpty { message += "\nstdout: \(stdout)" }
            return message
        }
    }
}

/// Small synchronous process runner that never invokes a shell.
public enum ProcessRunner {
    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        timeout: TimeInterval? = nil
    ) throws -> ProcessResult {
        let fm = FileManager.default
        let token = UUID().uuidString
        let stdoutURL = fm.temporaryDirectory
            .appendingPathComponent("remotedrive-\(token).out")
        let stderrURL = fm.temporaryDirectory
            .appendingPathComponent("remotedrive-\(token).err")
        fm.createFile(
            atPath: stdoutURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        fm.createFile(
            atPath: stderrURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        defer {
            try? fm.removeItem(at: stdoutURL)
            try? fm.removeItem(at: stderrURL)
        }

        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in environment {
                merged[key] = value
            }
            process.environment = merged
        }

        do {
            try process.run()
        } catch {
            throw ProcessRunnerError.launchFailed(
                executable: executable,
                detail: error.localizedDescription
            )
        }

        // Always bound the wait. A child blocked in an uninterruptible kernel
        // call (a dead FUSE mount is the common case here) ignores SIGKILL, so
        // `waitUntilExit()` would hang the caller forever.
        let effectiveTimeout = timeout ?? 60
        var timedOut = false
        let deadline = Date().addingTimeInterval(effectiveTimeout)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            timedOut = true
            process.terminate()
            let terminationDeadline = Date().addingTimeInterval(1.0)
            while process.isRunning && Date() < terminationDeadline {
                usleep(50_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                let killDeadline = Date().addingTimeInterval(1.0)
                while process.isRunning && Date() < killDeadline {
                    usleep(50_000)
                }
            }
        }

        let exited = !process.isRunning
        if exited {
            process.waitUntilExit()
        }
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stdoutData = (try? Data(contentsOf: stdoutURL)) ?? Data()
        let stderrData = (try? Data(contentsOf: stderrURL)) ?? Data()
        let stdout = String(decoding: stdoutData, as: UTF8.self)
        let stderr = String(decoding: stderrData, as: UTF8.self)

        if timedOut || !exited {
            throw ProcessRunnerError.timedOut(
                executable: executable,
                seconds: effectiveTimeout,
                stdout: stdout,
                stderr: stderr
            )
        }

        return ProcessResult(
            executable: executable,
            arguments: arguments,
            status: process.terminationStatus,
            signaled: process.terminationReason == .uncaughtSignal,
            stdout: stdout,
            stderr: stderr
        )
    }
}
