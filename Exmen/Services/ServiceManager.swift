import Foundation
import AppKit
import CryptoKit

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
                recordPID(of: existing) // keep_alive may have been toggled
                updated.append(existing)
                existingByName.removeValue(forKey: Self.identity(action.name))
            } else {
                // New service from config
                let service = ManagedService(action: action)
                service.onPidChange = { [weak self, weak service] in
                    guard let self, let service else { return }
                    service.processStart = service.pid.flatMap(Self.processStartTime)
                    self.recordPID(of: service)
                }
                adoptSurvivingProcess(for: service)
                updated.append(service)
            }
        }

        // Remaining entries in existingByName were deleted from config
        for removed in existingByName.values {
            if removed.state.isActive {
                // Dropped first, so that re-adding the config right away does
                // not adopt the process while it is still shutting down.
                removeRecord(atPath: recordPath(name: removed.action.name))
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
                // Do NOT terminate — let the process keep running. Its
                // record was written at start, so a crash of Exmen is covered too.
                recordPID(of: service)
            } else {
                // Graceful termination
                service.stop()
            }
        }
    }

    /// Call at app launch: forget processes that are gone, including those of
    /// services no longer in the config. Records of live ones are kept, because
    /// their config may come back.
    func removeDeadProcessRecords() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: pidDirectory)) ?? []
        for file in files where file.hasSuffix(Self.recordSuffix) || file.hasSuffix(Self.legacySuffix) {
            let path = (pidDirectory as NSString).appendingPathComponent(file)
            if livePID(recordedAt: path) == nil {
                removeRecord(atPath: path)
            }
        }
    }

    /// Call once at app launch, after services are registered. Registering
    /// adopts processes that survived the last quit, so none is started twice.
    /// Not called on config reload: a service the user stopped stays stopped.
    func startAutoStartServices() {
        for service in services
        where service.state == .stopped && service.action.serviceConfig?.resolvedAutoStart == true {
            start(service)
        }
    }

    // MARK: - Process records

    /// Records hold the PID and start time of a running keep_alive process.
    private static let recordSuffix = ".process"

    /// Exmen <= 1.3.2 wrote only the PID, on quit, to "<name verbatim>.pid".
    /// Read for migration, never written.
    private static let legacySuffix = ".pid"

    /// Reconnect a newly registered service to its process, if one survived an
    /// earlier quit or crash of Exmen.
    private func adoptSurvivingProcess(for service: ManagedService) {
        let name = service.action.name
        let current = recordPath(name: name)
        // Looked up in the listing: a path would also match names that only the
        // file system considers equal.
        let files = (try? FileManager.default.contentsOfDirectory(atPath: pidDirectory)) ?? []
        let legacy = files.first { $0 == name + Self.legacySuffix }
            .map { (pidDirectory as NSString).appendingPathComponent($0) }
        guard let pid = livePID(recordedAt: current) ?? legacy.flatMap(livePID(recordedAt:)) else { return }

        service.pid = pid // also writes the current record
        service.state = .running
        service.startedAt = Date() // approximate; real start time not persisted
        // terminalView is nil — output unavailable until restart. Start the
        // liveness monitor since there is no PTY delegate to deliver
        // processTerminated when the process exits.
        service.startLivenessMonitor()

        if let legacy, FileManager.default.fileExists(atPath: current) {
            removeRecord(atPath: legacy)
        }
    }

    /// Make the record match the service: present while a keep_alive process
    /// runs, absent otherwise.
    private func recordPID(of service: ManagedService) {
        // A service removed from config can exit after a new one took its name.
        let identity = Self.identity(service.action.name)
        guard !services.contains(where: { $0 !== service && Self.identity($0.action.name) == identity }) else { return }

        let path = recordPath(name: service.action.name)
        guard service.action.serviceConfig?.resolvedKeepAlive == true,
              // Only a real PID: 0 and negatives address process groups in kill(2).
              let pid = service.pid, pid > 0,
              // As observed when the PID was set. Asking again could describe a
              // stranger that has since been given the same PID.
              let start = service.processStart else {
            removeRecord(atPath: path)
            return
        }
        try? FileManager.default.createDirectory(atPath: pidDirectory, withIntermediateDirectories: true)
        try? "\(pid)\n\(start.tv_sec)\n\(start.tv_usec)".write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// The recorded PID, if it still belongs to the process that was recorded.
    /// macOS reuses PIDs, and adopting a stranger would let Stop kill it.
    private func livePID(recordedAt path: String) -> Int32? {
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let isLegacy = path.hasSuffix(Self.legacySuffix)
        let lines = content.split(whereSeparator: \.isNewline)
        let fields = lines.compactMap { Int($0) }
        guard fields.count == lines.count, fields.count == (isLegacy ? 1 : 3) else { return nil }
        // Reject 0 and negatives: both address process groups in kill(2).
        guard let pid = Int32(exactly: fields[0]), pid > 0,
              kill(pid, 0) == 0, let start = Self.processStartTime(pid) else { return nil }

        if isLegacy {
            // No start time in there, but the process must predate the file.
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            guard let written = attributes?[.modificationDate] as? Date else { return nil }
            return TimeInterval(start.tv_sec) <= written.timeIntervalSince1970 ? pid : nil
        }
        return fields[1] == start.tv_sec && fields[2] == Int(start.tv_usec) ? pid : nil
    }

    /// Hashed, because names are free text: they may look like paths, or differ
    /// only in ways the file system ignores ("Straße" and "Strasse" on APFS).
    private func recordPath(name: String) -> String {
        let identity = Self.identity(name).precomposedStringWithCanonicalMapping
        let file = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return (pidDirectory as NSString).appendingPathComponent(file + Self.recordSuffix)
    }

    /// unlink, unlike FileManager.removeItem, never deletes a directory.
    private func removeRecord(atPath path: String) {
        unlink(path)
    }

    /// Kernel start time of a process; with the PID it identifies one process.
    private static func processStartTime(_ pid: Int32) -> timeval? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_proc.p_un.__p_starttime
    }
}
