import Foundation
import RemoteDriveCore

// remotedrive-unmount
//
// Quit-time teardown for RemoteDrive. The app starts this process detached
// right before it exits; the helper unmounts every connection under
// /Volumes/RemoteDrive, detaches the sparsebundle, and removes leftover run
// state. It also works as a standalone repair tool:
//
//     remotedrive-unmount            # clean up dead mounts only
//     remotedrive-unmount --all      # also tear down connections still running
//     remotedrive-unmount --all --detach
//
// Exit status: 0 when every mount was cleared, 1 otherwise.

struct Options {
    var force = false
    var detachVolume = false
    var delay: TimeInterval = 0
    var retrySeconds: TimeInterval = 20
    var parentPID: Int32?
}

func usage() -> String {
    """
    用法: remotedrive-unmount [选项]

      --all              连同仍在运行的连接一起清理（退出应用时使用）
      --detach           清理完成后 detach RemoteDrive 卷
      --parent-pid PID   发起清理的应用进程号；若已有更新的实例在运行则跳过
      --delay 秒         开始前等待的时间（默认 0）
      --timeout 秒       每个挂载点重试卸载的总时长（默认 20）
      -h, --help         显示本帮助
    """
}

func parseOptions(_ arguments: [String]) throws -> Options {
    var options = Options()
    var index = 0

    func value(for flag: String) throws -> String {
        index += 1
        guard index < arguments.count else {
            throw HelperError.invalidArguments("\(flag) 缺少参数")
        }
        return arguments[index]
    }

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--all", "--force":
            options.force = true
        case "--detach":
            options.detachVolume = true
        case "--parent-pid":
            let raw = try value(for: argument)
            guard let pid = Int32(raw) else {
                throw HelperError.invalidArguments("无效的 pid: \(raw)")
            }
            options.parentPID = pid
        case "--delay":
            let raw = try value(for: argument)
            guard let seconds = TimeInterval(raw), seconds >= 0 else {
                throw HelperError.invalidArguments("无效的延迟: \(raw)")
            }
            options.delay = seconds
        case "--timeout":
            let raw = try value(for: argument)
            guard let seconds = TimeInterval(raw), seconds > 0 else {
                throw HelperError.invalidArguments("无效的超时: \(raw)")
            }
            options.retrySeconds = seconds
        case "-h", "--help":
            throw HelperError.helpRequested
        default:
            throw HelperError.invalidArguments("未知参数: \(argument)")
        }
        index += 1
    }
    return options
}

enum HelperError: Error, CustomStringConvertible {
    case invalidArguments(String)
    case helpRequested

    var description: String {
        switch self {
        case .invalidArguments(let detail): return detail
        case .helpRequested: return "help"
        }
    }
}

enum HelperLog {
    static let url = RemoteDrivePaths.logsDirectory
        .appendingPathComponent("unmount.log", isDirectory: false)

    static func write(_ message: String) {
        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] [\(getpid())] \(message)\n"
        let fm = FileManager.default
        try? fm.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        LogRotation.rotateIfNeeded(url)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: - Main

let arguments = Array(CommandLine.arguments.dropFirst())

let options: Options
do {
    options = try parseOptions(arguments)
} catch HelperError.helpRequested {
    print(usage())
    exit(0)
} catch {
    FileHandle.standardError.write(Data("\(error)\n\n\(usage())\n".utf8))
    exit(2)
}

let parentPID = options.parentPID ?? getpid()

if options.delay > 0 {
    Thread.sleep(forTimeInterval: options.delay)
}

// Safety net: some kernel calls on a dead FUSE mount cannot be bounded from
// inside (a stuck `readdir` or `hdiutil` used to leave this helper running for
// minutes). Never outlive the job: log it and exit so the next launch and the
// user see a clear failure instead of a zombie process.
//
// The budget is not fixed: each native NetFS state may hold `umount -f` for its
// full 120-second retry budget, so the watchdog must cover every one of them or
// it would kill the sweep and leave a sub-mount behind (issue #27).
let nativeStateCount = ((try? RunStateStore.loadAll()) ?? [])
    .filter { $0.protocolKind.isNative }
    .count
let watchdogSeconds = StaleStateReconciler.helperWatchdogSeconds(
    nativeStateCount: nativeStateCount
)
let watchdog = Thread {
    Thread.sleep(forTimeInterval: watchdogSeconds)
    HelperLog.write("watchdog: still running after \(Int(watchdogSeconds))s, exiting")
    _exit(1)
}
watchdog.stackSize = 128 * 1024
watchdog.start()

// A relaunch can beat the helper: the new instance then owns the volume. Tear
// down what the old instance left behind, but never touch the new instance's
// mounts and never detach its volume.
let newerInstancePID = AppInstance.recordedPID().flatMap { recorded -> Int32? in
    guard recorded != parentPID, CleanupService.isProcessRunning(recorded) else { return nil }
    return recorded
}
var detach = options.detachVolume
if let newerInstancePID {
    detach = false
    HelperLog.write("newer instance \(newerInstancePID) is running: keep its mounts, skip detach")
}

// The relaunch can also happen *during* the teardown above (unmounting a
// stubborn mount can take tens of seconds). Poll before every destructive step
// and stop as soon as a different instance records itself, otherwise this
// helper would unmount the fresh mounts and detach the volume under it.
let abortCheck: () -> Bool = {
    guard let recorded = AppInstance.recordedPID(),
          recorded != parentPID,
          recorded != newerInstancePID,
          CleanupService.isProcessRunning(recorded)
    else { return false }
    HelperLog.write("newer instance \(recorded) appeared: aborting teardown")
    return true
}

let report = StaleStateReconciler.reconcile(
    force: options.force,
    detachVolume: detach,
    retrySeconds: options.retrySeconds,
    protectSupervisorPID: newerInstancePID,
    abortCheck: abortCheck
)

var summary: [String] = []
summary.append("force=\(options.force) detach=\(detach)")
if report.aborted {
    summary.append("aborted=newer-instance")
}
if !report.removedStates.isEmpty {
    summary.append("states=\(report.removedStates.joined(separator: ","))")
}
if !report.unmounted.isEmpty {
    summary.append("unmounted=\(report.unmounted.joined(separator: ","))")
}
if !report.kept.isEmpty {
    summary.append("kept=\(report.kept.joined(separator: ","))")
}
if report.masterSweeps > 0 {
    summary.append("masters=\(report.masterSweeps)")
}
if report.detachedVolume {
    summary.append("detached")
}
if !report.failures.isEmpty {
    summary.append("failures=\(report.failures.joined(separator: " | "))")
}
HelperLog.write(summary.joined(separator: " "))

if report.failures.isEmpty {
    AppInstance.clearPID(ifMatching: parentPID)
    exit(0)
}
exit(1)
