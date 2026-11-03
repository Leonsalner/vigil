import Darwin
import Foundation
import SwiftUI
import os

/// B58: the app owns the write end; only an unexpected EOF asks the shell to reopen it.
@MainActor
final class CrashRelaunch: ObservableObject {
    static let shared = CrashRelaunch(
        storage: UserDefaults(suiteName: SettingsStore.suiteName) ?? .standard,
        packaged: NotificationClients.isPackagedApp(
            bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath)
    )
    static let settingKey = "reopenAfterCrash"
    @Published private(set) var isOn: Bool
    private let storage: SettingsStorage
    private let packaged: Bool
    private let io: WatcherIO
    private let now: () -> TimeInterval
    private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let launchedAt: TimeInterval
    private var waiting = false
    private var terminated = false
    private var writeFD: Int32?

    init(storage: SettingsStorage, packaged: Bool, io: WatcherIO = .live,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
             Task { @MainActor in
                 try? await Task.sleep(for: .seconds(delay))
                 action()
             }
         }) {
        self.storage = storage
        self.packaged = packaged
        self.io = io
        self.now = now
        self.schedule = schedule
        launchedAt = now()
        isOn = storage.object(forKey: Self.settingKey) as? Bool ?? true
    }

    func start() {
        guard packaged, isOn, !terminated, writeFD == nil else { return }
        let remaining = 30 - (now() - launchedAt)
        if remaining > 0 {
            guard !waiting else { return }
            waiting = true
            schedule(remaining) { [weak self] in
                self?.waiting = false
                self?.start()
            }
            return
        }
        do {
            let pipe = try io.makePipe()
            defer { io.close(pipe.read) }
            do {
                try io.spawn(pipe.read)
                writeFD = pipe.write
            } catch {
                io.close(pipe.write)
                throw error
            }
        } catch {
            Logger(subsystem: "com.leon.vigil", category: "crash-relaunch")
                .error("Could not start crash watcher: \(error.localizedDescription, privacy: .public)")
        }
    }

    func set(_ on: Bool) {
        isOn = on
        storage.set(on, forKey: Self.settingKey)
        if on { start() } else { disarm() }
    }

    /// Called first by both AppKit quit and the SIGINT/SIGTERM dispatch handler.
    func stopForTermination() {
        terminated = true
        disarm()
    }

    private func disarm() {
        guard let fd = writeFD else { return }
        writeFD = nil
        io.writeStop(fd)
        io.close(fd)
    }
}

@MainActor
struct WatcherIO {
    var makePipe: () throws -> (read: Int32, write: Int32)
    var spawn: (Int32) throws -> Void
    var writeStop: (Int32) -> Void
    var close: (Int32) -> Void

    static let live = WatcherIO(
        makePipe: {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw POSIXError(.EIO) }
            // Process() children must never keep the app's side of the pipe alive.
            guard fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0,
                  fcntl(fds[1], F_SETNOSIGPIPE, 1) == 0 else {
                Darwin.close(fds[0]); Darwin.close(fds[1])
                throw POSIXError(.EIO)
            }
            return (fds[0], fds[1])
        },
        spawn: { readFD in
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, readFD, STDIN_FILENO)
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setpgroup(&attributes, 0)
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
            let command = "read -r l; [ \"$l\" = stop ] || { sleep 2; exec /usr/bin/open \"$1\"; }"
            let strings: [String] = ["/bin/sh", "-c", command, "sh", Bundle.main.bundlePath]
            let args = strings.map { strdup($0) }
            let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
            let env = environment.map { strdup($0) }
            defer { env.forEach { free($0) } }
            var envp = env + [nil]
            defer { args.forEach { free($0) } }
            var argv = args + [nil]
            var pid: pid_t = 0
            let result = argv.withUnsafeMutableBufferPointer { argvPointer in
                envp.withUnsafeMutableBufferPointer { envPointer in
                    posix_spawn(&pid, "/bin/sh", &actions, &attributes, argvPointer.baseAddress!, envPointer.baseAddress!)
                }
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
            let child = pid
            DispatchQueue.global(qos: .utility).async {
                while waitpid(child, nil, 0) < 0 && errno == EINTR {}
            }
        },
        writeStop: { fd in
            let bytes = Array("stop\n".utf8)
            bytes.withUnsafeBytes { buffer in
                var sent = 0
                while sent < buffer.count {
                    let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: sent), buffer.count - sent)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    sent += count
                }
            }
        },
        close: { _ = Darwin.close($0) }
    )
}

struct CrashRelaunchRow: View {
    @ObservedObject private var recovery = CrashRelaunch.shared

    var body: some View {
        Toggle("Reopen Vigil after a crash", isOn: Binding(get: { recovery.isOn }, set: { recovery.set($0) }))
    }
}
