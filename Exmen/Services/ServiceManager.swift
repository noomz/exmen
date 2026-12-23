import Foundation
import AppKit
import CryptoKit

/// Singleton that manages all active ManagedService instances.
///
/// Responsible for:
/// - Registering services from config (preserving running services on reload)
/// - Starting, stopping, restarting services
/// - Opening the standalone output window for a service
/// - Process records, to reconnect to services that outlive Exmen
/// - Cleanup on app termination
@MainActor
class ServiceManager: ObservableObject {
    static let shared = ServiceManager()

    @Published var services: [ManagedService] = []

    /// Services removed from config whose process has not exited yet.
    private var stopping: [ManagedService] = []

    /// Service names declared by more than one config file. Only the first
    /// declaration is registered; the menu shows the conflict.
    @Published private(set) var duplicateNames: [String] = []

    private let pidDirectory: String

    /// App code uses `shared`; tests create isolated instances.
    init(pidDirectory: String = ServiceManager.defaultPIDDirectory) {
        self.pidDirectory = pidDirectory
    }

    deinit {
        if instanceLock >= 0 { close(instanceLock) }
    }

    /// Under XCTest even `shared` must stay away from the real records: the
    /// test host loads the user's config.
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
        _ = lockProblem // take the lock now, even without any service yet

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

        // Build lookup by name for existing services, including those still
        // shutting down after their config was removed: if it is back already,
        // their process must not get a second owner.
        var existingByName: [String: ManagedService] = [:]
        for svc in stopping + services {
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
                let service = ManagedService(action: action)
                service.onPidChange = { [weak self, weak service] in
                    guard let self, let service else { return }
                    service.processStart = service.pid.flatMap(Self.processStartTime)
                    self.recordPID(of: service)
                    if service.pid == nil { self.stopping.removeAll { $0 === service } }
                }
                adoptSurvivingProcess(for: service)
                updated.append(service)
            }
        }

        // Remaining entries in existingByName were deleted from config. Hold on
        // to them until their process is gone: stop() escalates to SIGKILL only
        // as long as the service exists.
        let alreadyStopping = stopping
        stopping = existingByName.values.filter { $0.state.isActive }
        for service in stopping where !alreadyStopping.contains(where: { $0 === service }) {
            service.stop()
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
    /// keep_alive services keep running and stay on record; others are stopped.
    func handleAppWillTerminate() {
        for service in services {
            guard let config = service.action.serviceConfig else { continue }

            if config.resolvedKeepAlive {
                // Do NOT terminate — let the process keep running. Its record
                // was written at start, except by a second copy of Exmen, which
                // must not replace one of the first.
                writeRecord(of: service, replacing: lockProblem == nil)
            } else {
                // Off the record first: relaunching at once, as an update does,
                // must not adopt the process while it is still shutting down.
                if lockProblem == nil, service.recordProblem == nil {
                    removeRecord(atPath: recordPath(name: service.action.name))
                }
                // Graceful termination
                service.stop()
            }
        }
    }

    /// Call at app launch: forget processes that are gone, including those of
    /// services no longer in the config. All other records are kept: a config
    /// may come back, and an unreadable record may describe a live process.
    func removeDeadProcessRecords() {
        guard lockProblem == nil else { return }
        for file in (try? recordFiles()) ?? [] {
            let path = (pidDirectory as NSString).appendingPathComponent(file)
            if case .gone = recordedProcess(atPath: path) {
                removeRecord(atPath: path)
            }
        }
    }

    /// Why no service was auto-started at launch. Nil if auto-start ran.
    @Published private(set) var autoStartProblem: String?

    /// Held until this process ends. A second copy of Exmen (a development
    /// build, say) must not start every service again, nor adopt and restart
    /// the processes of the first.
    private var instanceLock: Int32 = -1

    /// Why this copy may not manage process records. Nil if it holds the lock.
    private lazy var lockProblem: String? = {
        try? FileManager.default.createDirectory(atPath: pidDirectory, withIntermediateDirectories: true)
        let path = (pidDirectory as NSString).appendingPathComponent("auto-start.lock")
        // O_CLOEXEC: services must not inherit the lock and outlive us with it.
        instanceLock = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard instanceLock < 0 else { return nil }
        let error = errno
        return error == EWOULDBLOCK
            ? "Another copy of Exmen is running, so auto_start is off in this one."
            : "auto_start is off: cannot open \(path) (\(String(cString: strerror(error))))."
    }()

    /// Call once at app launch, after services are registered. Registering
    /// adopts processes that survived the last quit, so none is started twice.
    /// Not called on config reload: a service the user stopped stays stopped.
    func startAutoStartServices() {
        autoStartProblem = lockProblem
        guard autoStartProblem == nil else { return }
        for service in services
        where service.state == .stopped
            && service.action.serviceConfig?.resolvedAutoStart == true
            // Its process may still be running
            && service.recordProblem == nil {
            start(service)
            // Unrecorded, it could survive a crash unnoticed and be started
            // again next time. The menu shows the problem.
            if service.recordProblem != nil { stop(service) }
        }
    }

    // MARK: - Process records

    /// Records hold the PID and start time of a running service.
    private static let recordSuffix = ".process"

    /// Exmen <= 1.3.2 wrote only the PID, on quit, to "<name verbatim>.pid".
    /// Read for migration, never written.
    private static let legacySuffix = ".pid"

    private enum RecordedProcess {
        case running(Int32)
        case gone
        /// The record is there but does not tell. Its process may be running.
        case unknown(String)
    }

    /// Reconnect a newly registered service to its process, if one survived an
    /// earlier quit or crash of Exmen.
    private func adoptSurvivingProcess(for service: ManagedService) {
        guard lockProblem == nil else { return }
        let current = recordPath(name: service.action.name)
        let legacy: String?
        do {
            // Looked up in the listing: a path would also match names that only
            // the file system considers equal.
            let name = service.action.name + Self.legacySuffix
            let files = try recordFiles()
            legacy = (files.first { $0 == name } ?? files.first { Self.identity($0) == Self.identity(name) })
                .map { (pidDirectory as NSString).appendingPathComponent($0) }
        } catch {
            setRecordProblem("cannot list \(pidDirectory): \(error.localizedDescription)", of: service)
            return
        }

        var found = recordedProcess(atPath: current)
        if case .gone = found, let legacy { found = recordedProcess(atPath: legacy) }

        switch found {
        case .gone:
            return
        case .unknown(let problem):
            setRecordProblem(problem, of: service)
        case .running(let pid):
            service.pid = pid // also writes the current record
            service.state = .running
            service.startedAt = Date() // approximate; real start time not persisted
            // terminalView is nil — output unavailable until restart. Start the
            // liveness monitor since there is no PTY delegate to deliver
            // processTerminated when the process exits.
            service.startLivenessMonitor()

            // Only once the new record is known to describe the same process,
            // and not if the old one is about some other process.
            if let legacy,
               case .running(pid) = recordedProcess(atPath: legacy),
               case .running(pid) = recordedProcess(atPath: current) {
                removeRecord(atPath: legacy)
            }
        }
    }

    /// Make the record match the service: present while its process runs,
    /// absent otherwise. Not only for keep_alive, which is about quitting: any
    /// process may survive a crash of Exmen.
    private func recordPID(of service: ManagedService) {
        guard lockProblem == nil else { return }
        if service.pid != nil {
            writeRecord(of: service)
        } else if service.recordProblem == nil {
            removeRecord(atPath: recordPath(name: service.action.name))
        }
    }

    private func writeRecord(of service: ManagedService, replacing: Bool = true) {
        // Only a real PID: 0 and negatives address process groups in kill(2).
        guard let pid = service.pid, pid > 0 else { return }
        // As observed when the PID was set. Asking again could describe a
        // stranger that has since been given the same PID.
        guard let start = service.processStart else {
            return setRecordProblem("cannot inspect process \(pid)", of: service)
        }
        let path = recordPath(name: service.action.name)
        do {
            let record = "\(pid)\n\(start.tv_sec)\n\(start.tv_usec)"
            if replacing {
                try record.write(toFile: path, atomically: true, encoding: .utf8)
            } else {
                // link() publishes the finished file, or fails if one exists
                let draft = path + ".\(getpid())"
                defer { unlink(draft) }
                try record.write(toFile: draft, atomically: true, encoding: .utf8)
                guard link(draft, path) == 0 || errno == EEXIST else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            setRecordProblem(nil, of: service)
        } catch {
            setRecordProblem("cannot write \(path): \(error.localizedDescription)", of: service)
        }
    }

    private func setRecordProblem(_ problem: String?, of service: ManagedService) {
        guard service.recordProblem != problem else { return }
        objectWillChange.send() // the menu's warnings observe the manager
        service.recordProblem = problem
    }

    private func recordFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: pidDirectory)
            .filter { $0.hasSuffix(Self.recordSuffix) || $0.hasSuffix(Self.legacySuffix) }
    }

    /// Whether the process that was recorded is still running. macOS reuses
    /// PIDs, and adopting a stranger would let Stop kill it.
    private func recordedProcess(atPath path: String) -> RecordedProcess {
        var info = stat()
        if lstat(path, &info) != 0 && errno == ENOENT { return .gone }
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .unknown("cannot read \(path)")
        }
        let isLegacy = path.hasSuffix(Self.legacySuffix)
        let lines = content.split(whereSeparator: \.isNewline)
        let fields = lines.compactMap { Int($0) }
        guard fields.count == lines.count, fields.count == (isLegacy ? 1 : 3),
              // 0 and negatives address process groups in kill(2).
              let pid = Int32(exactly: fields[0]), pid > 0 else {
            return .unknown("cannot make sense of \(path)")
        }
        // Gone only if the system says so, not if it refuses to tell
        let start = Self.processStartTime(pid)
        let signalError = kill(pid, 0) == 0 ? 0 : errno
        if signalError == ESRCH { return .gone }
        guard let start else { return .unknown("cannot inspect process \(pid)") }

        let isSameProcess: Bool
        if isLegacy {
            // No start time in there, but the process must predate the file.
            let written = info.st_mtimespec
            isSameProcess = (start.tv_sec, Int(start.tv_usec) * 1000) <= (written.tv_sec, written.tv_nsec)
        } else {
            isSameProcess = fields[1] == start.tv_sec && fields[2] == Int(start.tv_usec)
        }
        guard isSameProcess else { return .gone }
        // The liveness check would take it for dead and start another
        return signalError == 0 ? .running(pid) : .unknown("not allowed to control process \(pid)")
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
