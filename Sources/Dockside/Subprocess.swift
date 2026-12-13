import Darwin
import Foundation
import os

enum Subprocess {
    /// Only `reap()` waits on `pid`, under the run lock, so the kernel cannot recycle it while it is stored.
    struct Run {
        var pid: pid_t?
        var cancelled = false
        var exitStatus: Int32?

        func terminate(using signal: Int32) {
            if let pid { kill(-pid, signal) }
        }

        mutating func reap() {
            guard let pid else { return }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, WNOHANG) } while result == -1 && errno == EINTR
            guard result != 0 else { return }
            // A signal death, or a child that is no longer ours, is a failure.
            exitStatus = result == pid && (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
            self.pid = nil
        }
    }

    typealias PipeEnds = (read: Int32, write: Int32)

    static func makePipe(nonblockingRead: Bool = true) -> PipeEnds? {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        // With stdio closed (a launchd GUI app) pipe() can return fds 0-2, which the child's dup2/close
        // file actions below would clobber, so move both ends above stderr.
        for index in ends.indices where ends[index] <= STDERR_FILENO {
            let moved = fcntl(ends[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
            guard moved != -1 else {
                ends.forEach { close($0) }
                return nil
            }
            close(ends[index])
            ends[index] = moved
        }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        // Close-on-exec keeps other spawns from holding the pipe open. Only the parent reads non-blocking.
        guard fcntl(readEnd, F_SETFD, FD_CLOEXEC) != -1, fcntl(writeEnd, F_SETFD, FD_CLOEXEC) != -1,
              !nonblockingRead || fcntl(readEnd, F_SETFL, O_NONBLOCK) != -1 else {
            ends.forEach { close($0) }
            return nil
        }
        return (readEnd, writeEnd)
    }

    static func spawn(at path: String, arguments: [String], input: PipeEnds? = nil,
                      output: PipeEnds, searchPath: String? = nil,
                      run: OSAllocatedUnfairLock<Run>) -> Bool {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return false }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return false }
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGPIPE)
        let stdin = if let input {
            posix_spawn_file_actions_adddup2(&actions, input.read, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        let ready = stdin == 0
            && posix_spawn_file_actions_adddup2(&actions, output.write, STDOUT_FILENO) == 0
            && posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
            && posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK
                                                          | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP)) == 0
            && posix_spawnattr_setpgroup(&attributes, 0) == 0
            && posix_spawnattr_setsigmask(&attributes, &noSignals) == 0
            && posix_spawnattr_setsigdefault(&attributes, &defaultSignals) == 0
        guard ready else { return false }
        let descriptors = [output.read, output.write] + (input.map { [$0.read, $0.write] } ?? [])
        for descriptor in descriptors {
            guard posix_spawn_file_actions_addclose(&actions, descriptor) == 0 else { return false }
        }
        let strings = ([path] + arguments).map { strdup($0) }
        defer { strings.forEach { free($0) } }
        guard strings.allSatisfy({ $0 != nil }) else { return false }
        let argv = strings + [nil]

        let pathEntry = searchPath.flatMap { strdup("PATH=\($0)") }
        defer { free(pathEntry) }
        var environment: [UnsafeMutablePointer<CChar>?] = []
        if let pathEntry {
            environment.append(pathEntry)
            var entry = environ
            while let variable = entry.pointee {
                if strncmp(variable, "PATH=", 5) != 0 { environment.append(variable) }
                entry = entry.advanced(by: 1)
            }
            environment.append(nil)
        }

        return run.withLockUnchecked { state in
            guard !state.cancelled else { return false }
            var pid: pid_t = 0
            let status = if environment.isEmpty {
                posix_spawn(&pid, path, &actions, &attributes, argv, environ)
            } else {
                posix_spawn(&pid, path, &actions, &attributes, argv, environment)
            }
            guard status == 0 else { return false }
            state.pid = pid
            return true
        }
    }

    /// Collect output through EOF and a successful exit within the same deadline.
    static func readOutput(at path: String, arguments: [String], timeout: Duration) -> Data? {
        guard let pipe = makePipe() else { return nil }
        defer { close(pipe.read) }
        let run = OSAllocatedUnfairLock(initialState: Run())
        let clock = SuspendingClock()
        let deadline = clock.now + timeout
        let launched = spawn(at: path, arguments: arguments, output: pipe, run: run)
        close(pipe.write)
        guard launched else { return nil }

        func exitStatus() -> Int32? {
            run.withLock { state in
                state.reap()
                return state.exitStatus
            }
        }

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        var stdoutOpen = true
        while clock.now < deadline {
            if stdoutOpen {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(pipe.read, $0.baseAddress, $0.count) }
                if count > 0 {
                    output.append(contentsOf: buffer.prefix(count))
                    continue
                }
                if count < 0 && errno == EINTR { continue }
                if count < 0 && errno != EAGAIN { break }
                stdoutOpen = count != 0
            }
            if !stdoutOpen, let status = exitStatus() { return status == 0 ? output : nil }
            Thread.sleep(forTimeInterval: 0.01)
        }

        // Keep signaling and reaping under the run lock so a reaped PID is never signaled.
        run.withLock { $0.terminate(using: SIGTERM) }
        let grace = clock.now + .milliseconds(100)
        while clock.now < grace {
            if exitStatus() != nil { return nil }
            Thread.sleep(forTimeInterval: 0.01)
        }
        run.withLock { $0.terminate(using: SIGKILL) }
        if exitStatus() == nil {
            // A kernel-delayed exit can finish reaping off the caller's queue.
            let pid = run.withLock { state in
                defer { state.pid = nil }
                return state.pid
            }
            if let pid { reapInBackground(pid) }
        }
        return nil
    }

    static func reapInBackground(_ pid: pid_t) {
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        }
    }
}
