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

    /// Under XCTest even `shared` must stay away from the real PID files: the
    /// test host loads the user's config, and its idle copies of their services
    /// would delete the files of the ones that are running.
    nonisolated static let defaultPIDDirectory: String = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return NSTemporaryDirectory() + "exmen-test-host-\(getpid())"
        }
        return NSHomeDirectory() + "/.config/exmen/services"
    }()

    /// What makes two service names the same service. The CLI ignores case, so
    /// everything else has to as well.
    private static func identity(_ name: String) -> String {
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
                recordPID(of: existing) // keep_alive may have been toggled
                updated.append(existing)
                existingByName.removeValue(forKey: Self.identity(action.name))
            } else {
                // New service from config
                let service = ManagedService(action: action)
                service.onPidChange = { [weak self, weak service] in
                    guard let self, let service else { return }
                    self.recordPID(of: service)
                }
                updated.append(service)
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
                // Do NOT terminate — let the process keep running. Its PID
                // file was written at start, so a crash of Exmen is covered too.
                recordPID(of: service)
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
            // Compared lowercased: Exmen <= 1.3.2 kept the case of the name.
            // A file without a service may belong to a config that comes back.
            guard let service = services.first(where: {
                Self.pidFileName(for: $0.action.name) == file.lowercased()
            }) else { continue }

            let path = (pidDirectory as NSString).appendingPathComponent(file)
            let recorded = readPIDFile(atPath: path)
            // Adopting the process below writes a current file.
            try? FileManager.default.removeItem(atPath: path)

            // Alive, and the same process we recorded: macOS reuses PIDs, and
            // adopting a stranger would let Stop kill it. Files written by
            // Exmen <= 1.3.2 have no start time and are trusted on PID alone.
            guard let (pid, startTime) = recorded, kill(pid, 0) == 0,
                  startTime == nil || startTime == Self.processStartTime(pid) else { continue }

            service.pid = pid
            service.state = .running
            service.startedAt = Date() // approximate; real start time not persisted
            // terminalView is nil — output unavailable until restart.
            // Start liveness monitor since there is no PTY delegate
            // to deliver processTerminated when the process exits.
            service.startLivenessMonitor()
        }
    }

    /// Call once at app launch, after `reconnectKeepAliveServices()`, so a
    /// keep_alive service that survived the last quit is not started twice.
    /// Not called on config reload: a service the user stopped stays stopped.
    func startAutoStartServices() {
        for service in services
        where service.state == .stopped && service.action.serviceConfig?.resolvedAutoStart == true {
            start(service)
        }
    }

    // MARK: - PID file helpers

    /// Make the PID file match the service: present while a keep_alive process
    /// runs, absent otherwise.
    private func recordPID(of service: ManagedService) {
        let path = pidFilePath(name: service.action.name)
        // A service removed from config can exit after a new one took its name.
        let identity = Self.identity(service.action.name)
        guard !services.contains(where: { $0 !== service && Self.identity($0.action.name) == identity }) else { return }

        guard service.action.serviceConfig?.resolvedKeepAlive == true,
              // Only a real PID: 0 and negatives address process groups in kill(2).
              let pid = service.pid, pid > 0,
              let startTime = Self.processStartTime(pid) else {
            try? FileManager.default.removeItem(atPath: path)
            return
        }
        try? FileManager.default.createDirectory(atPath: pidDirectory, withIntermediateDirectories: true)
        try? "\(pid)\n\(startTime)".write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func readPIDFile(atPath path: String) -> (pid: Int32, startTime: String?)? {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = content.split(whereSeparator: \.isNewline)
        // Reject 0 and negatives: both address process groups in kill(2).
        guard let first = lines.first, let pid = Int32(first), pid > 0 else { return nil }
        return (pid, lines.count > 1 ? String(lines[1]) : nil)
    }

    private func pidFilePath(name: String) -> String {
        (pidDirectory as NSString).appendingPathComponent(Self.pidFileName(for: name))
    }

    /// Names are free text, so escape what would make one a path ("API/Dev",
    /// "../x"), and "%" so that no two names share a file.
    private static func pidFileName(for name: String) -> String {
        // Everything else, "·" included, stays as is to match files written by
        // Exmen <= 1.3.2. Lowercase hex, because names are compared lowercased.
        identity(name)
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "/", with: "%2f")
            .replacingOccurrences(of: "\0", with: "%00")
            + ".pid"
    }

    /// Kernel start time of a process; with the PID it identifies one process.
    private static func processStartTime(_ pid: Int32) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return "\(start.tv_sec).\(start.tv_usec)"
    }
}
