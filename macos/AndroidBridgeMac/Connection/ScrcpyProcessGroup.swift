import Darwin
import Foundation

/// Owns one `scrcpy` child in its own POSIX process group (`POSIX_SPAWN_SETPGROUP`)
/// so teardown sends signals to `-pgid` and verifies emptiness via `pgrep -g`,
/// ensuring forked `adb` children never survive a cast stop or crash.
final class ScrcpyProcessGroup: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var leaderPID: pid_t = 0
    private(set) var groupID: pid_t = 0
    private(set) var label: String
    private(set) var isAdopted: Bool = false

    private var hasExited: Bool = false
    private var terminationDispatched: Bool = false
    private var adoptedExitSource: DispatchSourceProcess?
    private var stderrReadHandle: FileHandle?
    private let stderrTail = StderrTail()

    var onTermination: (@Sendable (Int32, String?) -> Void)?

    private final class StderrTail: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func append(_ chunk: String) {
            lock.lock()
            for line in chunk.split(separator: "\n") {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty {
                    lines.append(t)
                    if lines.count > 12 { lines.removeFirst() }
                }
            }
            lock.unlock()
        }

        func lastMeaningfulLine() -> String? {
            lock.lock()
            defer { lock.unlock() }
            return lines.last(where: { $0.contains("ERROR") || $0.contains("error") }) ?? lines.last
        }
    }

    init(label: String) {
        self.label = label
    }

    var isRunning: Bool {
        lock.lock()
        let pid = leaderPID
        let exited = hasExited
        lock.unlock()
        guard pid > 0, !exited else { return false }
        return Darwin.kill(pid, 0) == 0
    }

    /// Launches `executable` directly via `posix_spawn` (no `/bin/sh`) with `POSIX_SPAWN_SETPGROUP`
    /// so the child starts its own POSIX process group (`pgid == pid`).
    func launch(executable: String, args: [String], env: [String: String]) throws {
        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
                NSLocalizedDescriptionKey: "pipe() failed: \(String(cString: strerror(errno)))"
            ])
        }
        let errReadFD = pipeFDs[0]
        let errWriteFD = pipeFDs[1]

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, errWriteFD, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, errReadFD)
        posix_spawn_file_actions_addclose(&fileActions, errWriteFD)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        var argvPtrs: [UnsafeMutablePointer<CChar>?] = ([executable] + args).map { strdup($0) } + [nil]
        defer { for ptr in argvPtrs { free(ptr) } }

        let envStrings = env.map { "\($0.key)=\($0.value)" }
        var envPtrs: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in envPtrs { free(ptr) } }

        var spawnedPID: pid_t = 0
        let rc = posix_spawn(&spawnedPID, executable, &fileActions, &attr, &argvPtrs, &envPtrs)
        _ = Darwin.close(errWriteFD)

        guard rc == 0, spawnedPID > 0 else {
            _ = Darwin.close(errReadFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc), userInfo: [
                NSLocalizedDescriptionKey: "posix_spawn failed: \(String(cString: strerror(rc)))"
            ])
        }

        let errHandle = FileHandle(fileDescriptor: errReadFD, closeOnDealloc: true)
        lock.lock()
        self.leaderPID = spawnedPID
        self.groupID = spawnedPID
        self.isAdopted = false
        self.hasExited = false
        self.terminationDispatched = false
        self.stderrReadHandle = errHandle
        let activeLabel = self.label
        lock.unlock()

        NSLog("AndroidBridge/ScrcpyProcessGroup: launched label=%@ pid=%d pgid=%d", activeLabel, spawnedPID, spawnedPID)

        let pid = spawnedPID
        let tail = self.stderrTail
        errHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                tail.append(text)
            }
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var rawStatus: Int32 = 0
            while Darwin.waitpid(pid, &rawStatus, 0) < 0 {
                if errno == EINTR { continue }
                break
            }
            errHandle.readabilityHandler = nil
            try? errHandle.close()

            let exitCode: Int32
            if (rawStatus & 0x7f) == 0 {
                exitCode = (rawStatus >> 8) & 0xff
            } else {
                exitCode = -(rawStatus & 0x7f)
            }

            guard let self else { return }
            self.dispatchTerminationIfNeeded(exitStatus: exitCode)
        }
    }

    /// Adopts an externally launched `scrcpy` PID. Joins a dedicated group if `getpgid == pid`
    /// or `setpgid(pid, pid)` succeeds; otherwise logs `label=adopted/ungrouped` and falls back to single-PID kill.
    func adopt(existingPID pid: pid_t) {
        let curPgid = Darwin.getpgid(pid)
        let resolvedGroup: pid_t
        let resolvedLabel: String
        if curPgid == pid {
            resolvedGroup = pid
            resolvedLabel = "adopted"
        } else if Darwin.setpgid(pid, pid) == 0 {
            resolvedGroup = pid
            resolvedLabel = "adopted"
        } else {
            resolvedGroup = 0
            resolvedLabel = "adopted/ungrouped"
        }

        lock.lock()
        self.leaderPID = pid
        self.groupID = resolvedGroup
        self.label = resolvedLabel
        self.isAdopted = true
        self.hasExited = false
        self.terminationDispatched = false
        self.adoptedExitSource?.cancel()

        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in
            self?.dispatchTerminationIfNeeded(exitStatus: 0)
        }
        self.adoptedExitSource = src
        lock.unlock()

        NSLog("AndroidBridge/ScrcpyProcessGroup: adopted label=%@ pid=%d pgid=%d", resolvedLabel, pid, resolvedGroup)
        src.resume()
    }

    /// Sends SIGTERM immediately without waiting (for asynchronous MainActor stop initiation).
    func sendSignalSIGTERM() {
        lock.lock()
        let pid = leaderPID
        let pgid = groupID
        lock.unlock()
        guard pid > 0 else { return }
        if pgid > 0 {
            _ = Darwin.kill(-pgid, SIGTERM)
        } else {
            _ = Darwin.kill(pid, SIGTERM)
        }
    }

    /// Sends SIGTERM to the group, waits up to `graceSeconds`, escalates to SIGKILL,
    /// then verifies no processes remain in the group.
    @discardableResult
    func terminateGroup(graceSeconds: Double = 1.0) -> Bool {
        lock.lock()
        let pid = leaderPID
        let pgid = groupID
        let exited = hasExited
        lock.unlock()

        if pid <= 0 && pgid <= 0 {
            return true
        }
        if exited && isGroupEmpty() {
            return true
        }

        if pgid > 0 {
            _ = Darwin.kill(-pgid, SIGTERM)
        } else if pid > 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }

        let deadline = Date().addingTimeInterval(max(graceSeconds, 0))
        while !isGroupEmpty() && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.025)
        }

        if !isGroupEmpty() {
            if pgid > 0 {
                _ = Darwin.kill(-pgid, SIGKILL)
            } else if pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            let killDeadline = Date().addingTimeInterval(0.2)
            while !isGroupEmpty() && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }

        let empty = isGroupEmpty()
        if !empty {
            NSLog("AndroidBridge/ScrcpyProcessGroup: group not empty after SIGKILL (label=%@ pid=%d pgid=%d)", label, pid, pgid)
        }
        return empty
    }

    /// Returns `true` only when no live process survives in the owned process group.
    func isGroupEmpty() -> Bool {
        lock.lock()
        let pid = leaderPID
        let pgid = groupID
        let adopted = isAdopted
        let exited = hasExited
        lock.unlock()

        if pgid > 0 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            p.arguments = ["-g", "\(pgid)"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if p.terminationStatus != 0 {
                    return true
                }
                let survived = (String(data: data, encoding: .utf8) ?? "")
                    .split(separator: "\n")
                    .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                if adopted && exited {
                    return survived.allSatisfy { $0 == pid && Darwin.kill($0, 0) != 0 }
                }
                return survived.isEmpty
            } catch {
                // Fall back to direct PID liveness probe if pgrep cannot run.
            }
        }

        if pid > 0 {
            if exited && !adopted {
                return true
            }
            return Darwin.kill(pid, 0) != 0
        }
        return true
    }

    private func dispatchTerminationIfNeeded(exitStatus: Int32) {
        lock.lock()
        hasExited = true
        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        if terminationDispatched {
            lock.unlock()
            return
        }
        terminationDispatched = true
        let cb = onTermination
        stderrReadHandle?.readabilityHandler = nil
        stderrReadHandle = nil
        lock.unlock()

        cb?(exitStatus, stderrTail.lastMeaningfulLine())
    }

    deinit {
        adoptedExitSource?.cancel()
        adoptedExitSource = nil
        stderrReadHandle?.readabilityHandler = nil
        if leaderPID > 0 && (!hasExited || !isGroupEmpty()) {
            _ = terminateGroup(graceSeconds: 0.2)
        }
    }
}
