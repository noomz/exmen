import Foundation
import AppKit

/// Singleton that manages all active ManagedService instances.
///
/// Responsible for:
/// - Registering services from config (preserving running services on reload)
/// - Starting, stopping, restarting services
/// - Opening the standalone output window for a service
/// - PID file management for keep_alive services
/// - Cleanup on app termination
@MainActor
class ServiceManager: ObservableObject {
    static let shared = ServiceManager()

    @Published var services: [ManagedService] = []

    /// Service names declared by more than one config file. Only the first
    /// declaration is registered; the menu shows the conflict.
    @Published private(set) var duplicateNames: [String] = []

    private let pidDirectory: String

    /// App code uses `shared`; tests create isolated instances.
    init(pidDirectory: String = ServiceManager.defaultPIDDirectory) {
        self.pidDirectory = pidDirectory
    }

    deinit {
        if autoStartLock >= 0 { close(autoStartLock) }
    }

    /// The test host loads the user's config, so under XCTest even `shared`
    /// must stay away from the real PID files.
    nonisolated static let defaultPIDDirectory: String = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return NSTemporaryDirectory() + "exmen-test-host-\(getpid())"
        }
        return NSHomeDirectory() + "/.config/exmen/services"
    }()

    /// What makes two service names the same service. The CLI ignores case, so
    /// everything else has to as well.
    static func identity(_ name: String) -> String {
        name.lowercased()
    }

    // MARK: - Registration

    /// Sync services list from the latest loaded actions.
    /// Running services whose config was NOT deleted are preserved.
    /// New services are added. Deleted services are removed (stopped first if running).
    func register(_ actions: [Action]) {
        // Names identify services everywhere (reloads, CLI, PID files), so a
        // second service with the same name could not be managed once running.
        var seenNames = Set<String>()
        var duplicates: [String] = []
        let serviceActions = actions.filter { action in
            guard action.isService else { return false }
            guard seenNames.insert(Self.identity(action.name)).inserted else {
                duplicates.append(action.name)
                return false
            }
            return true
        }
        duplicateNames = duplicates

        // Build lookup by name for existing services
        var existingByName: [String: ManagedService] = [:]
        for svc in services {
            existingByName[Self.identity(svc.action.name)] = svc
        }

        var updated: [ManagedService] = []

        for action in serviceActions {
            if let existing = existingByName[Self.identity(action.name)] {
                // Config reload: preserve running service, don't restart it,
                // but adopt the reparsed config so edits take effect on the
                // next start rather than being silently dropped.
                existing.updateConfig(from: action)
                updated.append(existing)
                existingByName.removeValue(forKey: Self.identity(action.name))
            } else {
                // New service from config
                updated.append(ManagedService(action: action))
            }
        }

        // Remaining entries in existingByName were deleted from config
        for removed in existingByName.values {
            if removed.state.isActive {
                removed.stop()
            }
        }

        services = updated
    }

    // MARK: - Hook updates

    /// Apply a hook update to a service's action by ID (called from StatusPoller)
    func applyHookUpdate(_ update: HookUpdate, to actionId: UUID) {
        guard let index = services.firstIndex(where: { $0.id == actionId }) else {
            return
        }
        services[index].action.applyHookUpdate(update)
    }

    // MARK: - Lifecycle control

    /// Start a service on the user's behalf. A manual start always gets a full
    /// restart budget, so a service parked in `.crashed` can be retried.
    func start(_ service: ManagedService) {
        service.resetRestartBudget()
        service.start()
    }

    func stop(_ service: ManagedService) {
        service.stop()
    }

    func restart(_ service: ManagedService) {
        service.restart()
    }

    // MARK: - Output window

    /// Open (or bring to front) the standalone output window for the given service.
    func showOutput(for service: ManagedService) {
        if service.outputWindow == nil {
            let window = ServiceOutputWindow(for: service)
            service.outputWindow = window
        }
        service.outputWindow?.showWindow(nil)
        service.outputWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - App lifecycle

    /// Call from AppDelegate/App when the application is about to terminate.
    /// keep_alive services are persisted via PID file; others are terminated.
    func handleAppWillTerminate() {
        for service in services {
            guard let config = service.action.serviceConfig else { continue }

            if config.resolvedKeepAlive {
                // Write PID file so we can reconnect on next launch.
                // Only a real PID: persisting 0 would make the reconnect path
                // call kill(0, 0), which targets our own process group and
                // always succeeds — resurrecting a dead service as .running.
                if let pid = service.pid, pid > 0 {
                    writePIDFile(name: service.action.name, pid: pid)
                }
                // Do NOT terminate — let the process keep running
            } else {
                // Graceful termination
                service.stop()
            }
        }
    }

    /// Call at app launch to reconnect to any still-running keep_alive services.
    func reconnectKeepAliveServices() {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: pidDirectory) else { return }

        for file in files where file.hasSuffix(".pid") {
            let name = String(file.dropLast(4))
            guard let pid = readPIDFile(name: name) else { continue }

            // Check if process is still alive
            if kill(pid, 0) == 0 {
                // Find matching service in the registered list
                if let service = services.first(where: { $0.action.name == name }) {
                    service.pid = pid
                    service.state = .running
                    service.startedAt = Date() // approximate; real start time not persisted
                    // terminalView is nil — output unavailable until restart.
                    // Start liveness monitor since there is no PTY delegate
                    // to deliver processTerminated when the process exits.
                    service.startLivenessMonitor()
                }
                // If no matching service found, the config may have been deleted; leave PID file
            } else {
                // Process dead — clean up stale PID file
                deletePIDFile(name: name)
            }
        }
    }

    /// Services that ask for both auto_start and keep_alive. They are not
    /// auto-started: their process may have outlived Exmen without a usable PID
    /// file (after a crash, say), and starting would launch a second copy.
    var autoStartConflicts: [ManagedService] {
        services.filter {
            guard let config = $0.action.serviceConfig else { return false }
            return config.resolvedAutoStart && config.resolvedKeepAlive
        }
    }

    /// Why no service was auto-started at launch. Nil if auto-start ran.
    @Published private(set) var autoStartProblem: String?

    /// Held until this process ends, so that a second copy of Exmen (a
    /// development build, say) does not start every service again.
    private var autoStartLock: Int32 = -1

    /// Returns why the lock could not be taken, or nil once it is held.
    private func acquireAutoStartLock() -> String? {
        guard autoStartLock < 0 else { return nil }
        try? FileManager.default.createDirectory(atPath: pidDirectory, withIntermediateDirectories: true)
        let path = (pidDirectory as NSString).appendingPathComponent("auto-start.lock")
        // O_CLOEXEC: services must not inherit the lock and outlive us with it.
        autoStartLock = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard autoStartLock < 0 else { return nil }
        let error = errno
        return error == EWOULDBLOCK
            ? "Another copy of Exmen is running, so auto_start is off in this one."
            : "auto_start is off: cannot open \(path) (\(String(cString: strerror(error))))."
    }

    /// Call once at app launch. Not called on config reload: a service the
    /// user stopped stays stopped.
    func startAutoStartServices() {
        autoStartProblem = acquireAutoStartLock()
        guard autoStartProblem == nil else { return }
        let conflicts = autoStartConflicts
        for service in services
        where service.state == .stopped
            && service.action.serviceConfig?.resolvedAutoStart == true
            && !conflicts.contains(where: { $0 === service }) {
            start(service)
        }
    }

    // MARK: - PID file helpers

    private func writePIDFile(name: String, pid: Int32) {
        try? FileManager.default.createDirectory(atPath: pidDirectory, withIntermediateDirectories: true)
        let path = (pidDirectory as NSString).appendingPathComponent("\(name).pid")
        try? String(pid).write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func readPIDFile(name: String) -> Int32? {
        let path = (pidDirectory as NSString).appendingPathComponent("\(name).pid")
        guard let content = try? String(contentsOfFile: path, encoding: .utf8),
              let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)),
              // Reject 0 and negatives: both address process groups in kill(2).
              pid > 0 else {
            return nil
        }
        return pid
    }

    private func deletePIDFile(name: String) {
        let path = (pidDirectory as NSString).appendingPathComponent("\(name).pid")
        try? FileManager.default.removeItem(atPath: path)
    }
}
