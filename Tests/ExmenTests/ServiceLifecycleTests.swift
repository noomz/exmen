import XCTest
@testable import Exmen

// Regression tests for the managed-service menu: status dot colour, stoppability
// from every state, config adoption on reload, and the restart budget that
// bounds a crash loop.

@MainActor
final class ServiceLifecycleTests: XCTestCase {

    // MARK: - Helpers

    private func makeServiceAction(
        name: String = "Test Service",
        command: String = "/bin/echo",
        args: [String]? = ["hello"],
        restart: RestartPolicy? = nil,
        maxRestarts: Int? = nil,
        autoStart: Bool? = nil,
        keepAlive: Bool = false
    ) -> Action {
        let config = ServiceConfig(
            command: command,
            args: args,
            restart: restart,
            max_restarts: maxRestarts,
            keep_alive: keepAlive,
            auto_start: autoStart,
            working_dir: nil,
            env: nil
        )
        return Action(
            name: name,
            icon: "gear",
            description: "",
            serviceConfig: config,
            isService: true
        )
    }

    // MARK: - Status dot colour

    // A status script reporting "not running" must paint the dot red.
    // "not running" contains "running", so matching positives first turned a
    // dead service green while the row text said "not running".
    func testNotRunningStatusIsRed() {
        XCTAssertEqual(ServiceState.dotColor(state: .stopped, hookStatus: "not running"), .red)
    }

    func testNotRunningStatusIsRedEvenWhenStateSaysRunning() {
        XCTAssertEqual(ServiceState.dotColor(state: .running, hookStatus: "not running"), .red)
    }

    func testRunningStatusIsGreen() {
        XCTAssertEqual(ServiceState.dotColor(state: .stopped, hookStatus: "running on :8787"), .green)
    }

    func testInactiveStatusIsRedNotGreen() {
        // "inactive" contains "active"
        XCTAssertEqual(ServiceState.dotColor(state: .running, hookStatus: "inactive"), .red)
    }

    func testCrashedStatusIsRed() {
        XCTAssertEqual(ServiceState.dotColor(state: .running, hookStatus: "crashed"), .red)
    }

    func testStatusMatchingIsCaseInsensitive() {
        XCTAssertEqual(ServiceState.dotColor(state: .stopped, hookStatus: "NOT RUNNING"), .red)
        XCTAssertEqual(ServiceState.dotColor(state: .stopped, hookStatus: "Running"), .green)
    }

    func testNilStatusFallsBackToState() {
        XCTAssertEqual(ServiceState.dotColor(state: .running, hookStatus: nil), .green)
        XCTAssertEqual(ServiceState.dotColor(state: .crashed, hookStatus: nil), .red)
        XCTAssertEqual(ServiceState.dotColor(state: .stopped, hookStatus: nil), .gray)
        XCTAssertEqual(ServiceState.dotColor(state: .restarting, hookStatus: nil), .yellow)
    }

    func testUnrecognisedStatusFallsBackToState() {
        XCTAssertEqual(ServiceState.dotColor(state: .restarting, hookStatus: "reticulating splines"), .yellow)
    }

    // MARK: - stop() is valid from every state

    // The old guard only accepted .running/.starting, so Stop was a silent
    // no-op exactly when a service was cycling through a crash loop.
    func testStopFromRestartingSettlesAtStopped() {
        let service = ManagedService(action: makeServiceAction())
        service.state = .restarting

        service.stop()

        XCTAssertEqual(service.state, .stopped)
    }

    func testStopFromCrashedSettlesAtStopped() {
        let service = ManagedService(action: makeServiceAction())
        service.state = .crashed

        service.stop()

        XCTAssertEqual(service.state, .stopped)
    }

    func testStopFromStoppedIsANoOp() {
        let service = ManagedService(action: makeServiceAction())

        service.stop()

        XCTAssertEqual(service.state, .stopped)
    }

    func testStopClearsPid() {
        let service = ManagedService(action: makeServiceAction())
        service.state = .crashed
        service.pid = Int32.max

        service.stop()

        XCTAssertNil(service.pid)
    }

    func testStopReconnectedProcess() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let service = ManagedService(action: makeServiceAction())
        service.pid = process.processIdentifier
        service.state = .running
        service.stop()

        let stopped = await waitForState(service, timeout: 10) { $0 == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertFalse(process.isRunning)
        XCTAssertNil(service.pid)
    }

    func testRestartReconnectedProcess() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let service = ManagedService(action: makeServiceAction(command: "/bin/sleep", args: ["60"]))
        service.pid = process.processIdentifier
        service.state = .running
        service.restart()

        let restarted = await waitForState(service, timeout: 10) { $0 == .running }
        XCTAssertTrue(restarted)
        XCTAssertFalse(process.isRunning)
        XCTAssertNotNil(service.terminalView)
        service.stop()
    }

    // MARK: - Missing / invalid configuration fails loudly

    func testStartWithoutServiceConfigReportsError() {
        let action = Action(name: "Broken", isService: true)  // no serviceConfig
        let service = ManagedService(action: action)

        service.start()

        XCTAssertEqual(service.state, .crashed)
        XCTAssertNotNil(service.lastError, "a service that cannot start must say why")
    }

    func testStartWithMissingExecutableReportsError() {
        let service = ManagedService(
            action: makeServiceAction(command: "/nonexistent/definitely/not/here", args: nil)
        )

        service.start()

        XCTAssertEqual(service.state, .crashed)
        XCTAssertEqual(
            service.lastError,
            "command not found or not executable: /nonexistent/definitely/not/here"
        )
    }

    // MARK: - Config adoption across reloads

    // ServiceManager keeps the ManagedService instance across config reloads so
    // a running process is not disturbed; it must still adopt the new config.
    func testUpdateConfigAdoptsNewCommand() {
        let service = ManagedService(action: makeServiceAction(command: "/bin/echo"))

        service.updateConfig(from: makeServiceAction(command: "/bin/cat"))

        XCTAssertEqual(service.action.serviceConfig?.command, "/bin/cat")
    }

    func testUpdateConfigPreservesHookDrivenDisplayFields() {
        let service = ManagedService(action: makeServiceAction())
        service.action.applyHookUpdate(
            HookUpdate(title: "Live Title", status: "running on :8787", badge: "OK", icon: "bolt")
        )

        service.updateConfig(from: makeServiceAction(command: "/bin/cat"))

        XCTAssertEqual(service.action.dynamicTitle, "Live Title")
        XCTAssertEqual(service.action.dynamicStatus, "running on :8787")
        XCTAssertEqual(service.action.dynamicBadge, "OK")
        XCTAssertEqual(service.action.dynamicIcon, "bolt")
    }

    func testUpdateConfigKeepsStableIdentity() {
        // Action.init(from:) mints a fresh UUID per parse; ManagedService.id is
        // the stable key StatusPoller and ServiceManager route hook updates on.
        let service = ManagedService(action: makeServiceAction())
        let originalId = service.id

        service.updateConfig(from: makeServiceAction())

        XCTAssertEqual(service.id, originalId)
    }

    // MARK: - Auto start

    func testLaunchStartsOnlyAutoStartServices() throws {
        let manager = ServiceManager(pidDirectory: try makePIDDirectory())
        manager.register([
            makeServiceAction(name: "Auto", command: "/bin/sleep", args: ["30"], autoStart: true),
            makeServiceAction(name: "Off", command: "/bin/sleep", args: ["30"], autoStart: false),
            makeServiceAction(name: "Unset", command: "/bin/sleep", args: ["30"])
        ])
        defer { manager.services.forEach { $0.stop() } }

        manager.startAutoStartServices()

        XCTAssertEqual(manager.services.map(\.state), [.running, .stopped, .stopped])
    }

    func testAutoStartLeavesReconnectedServiceAlone() throws {
        let manager = ServiceManager(pidDirectory: try makePIDDirectory())
        manager.register([makeServiceAction(command: "/bin/sleep", args: ["30"], autoStart: true)])
        let service = manager.services[0]
        service.state = .running

        manager.startAutoStartServices()

        XCTAssertNil(service.terminalView, "must not launch a second process")
    }

    func testReloadDoesNotStartAutoStartService() throws {
        let manager = ServiceManager(pidDirectory: try makePIDDirectory())
        let action = makeServiceAction(autoStart: true)
        manager.register([action])
        manager.register([action])

        XCTAssertEqual(manager.services.map(\.state), [.stopped])
    }

    // MARK: - Process records of keep_alive services

    private func makePIDDirectory() throws -> String {
        let dir = NSTemporaryDirectory() + "exmen-pids-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    private func spawn(_ command: String = "exec /bin/sleep 60") throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        try process.run()
        addTeardownBlock { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        return process
    }

    /// Drop a manager the way a crash would: its processes live on, and none of
    /// its shutdown code runs.
    private func crash(_ manager: inout ServiceManager?, in dir: String) async throws {
        weak var released = manager
        manager = nil
        XCTAssertNil(released)
        // A child just forked holds the lock too, until its exec closes it.
        for _ in 0..<100 {
            let lock = open(dir + "/auto-start.lock", O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            if lock >= 0 { close(lock); return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("lock was not released")
    }

    /// Run `action` under a manager that then crashes.
    private func leaveRunning(_ action: Action, in dir: String) async throws -> ManagedService {
        var manager: ServiceManager? = ServiceManager(pidDirectory: dir)
        manager?.register([action])
        let service = try XCTUnwrap(manager?.services[0])
        manager?.start(service)
        try await crash(&manager, in: dir)
        XCTAssertEqual(service.state, .running)
        return service
    }

    private func records(in dir: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir).filter { !$0.hasSuffix(".lock") }
    }

    private func sleeper(_ name: String = "Test Service", autoStart: Bool = false, keepAlive: Bool = true) -> Action {
        makeServiceAction(name: name, command: "/bin/sleep", args: ["60"], autoStart: autoStart, keepAlive: keepAlive)
    }

    func testTestRunsDoNotUseTheRealPIDDirectory() {
        XCTAssertFalse(ServiceManager.defaultPIDDirectory.contains(".config/exmen"))
    }

    func testServiceSurvivingCrashIsReconnectedNotStartedAgain() async throws {
        let dir = try makePIDDirectory()
        let original = try await leaveRunning(sleeper(autoStart: true), in: dir)

        let relaunched = ServiceManager(pidDirectory: dir)
        relaunched.register([sleeper(autoStart: true)])
        relaunched.startAutoStartServices()

        let service = relaunched.services[0]
        XCTAssertEqual(service.state, .running)
        XCTAssertNotNil(service.pid)
        XCTAssertEqual(service.pid, original.pid)
        XCTAssertNil(service.terminalView, "must not launch a second process")

        service.stop()
        let stopped = await waitForState(service, timeout: 20) { $0 == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(try records(in: dir), [])
    }

    // A crash skips the shutdown that would have stopped it.
    func testServiceWithoutKeepAliveSurvivingCrashIsNotDoubled() async throws {
        let dir = try makePIDDirectory()
        let action = sleeper(autoStart: true, keepAlive: false)
        let original = try await leaveRunning(action, in: dir)
        defer { original.stop() }

        let relaunched = ServiceManager(pidDirectory: dir)
        relaunched.register([action])
        relaunched.startAutoStartServices()

        XCTAssertNotNil(relaunched.services[0].pid)
        XCTAssertEqual(relaunched.services[0].pid, original.pid)
        XCTAssertNil(relaunched.services[0].terminalView, "must not launch a second process")
    }

    func testQuitKeepsOnlyKeepAliveServicesOnRecord() throws {
        let dir = try makePIDDirectory()
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper("Keep"), sleeper("Stop", keepAlive: false)])
        manager.services.forEach(manager.start)
        defer { manager.services[0].stop() }
        XCTAssertEqual(try records(in: dir).count, 2)

        manager.handleAppWillTerminate()

        XCTAssertEqual(try records(in: dir).count, 1)
        XCTAssertEqual(manager.services[0].state, .running)
    }

    func testAutoStartStartsKeepAliveServiceThatIsNotRunning() throws {
        let manager = ServiceManager(pidDirectory: try makePIDDirectory())
        manager.register([sleeper(autoStart: true)])
        defer { manager.services[0].stop() }

        manager.startAutoStartServices()

        XCTAssertEqual(manager.services[0].state, .running)
    }

    // Its process may be running, so it must be neither forgotten nor doubled.
    func testUnreadableRecordIsKeptAndBlocksAutoStart() async throws {
        let dir = try makePIDDirectory()
        let original = try await leaveRunning(sleeper(autoStart: true), in: dir)
        defer { original.stop() }
        let file = dir + "/" + (try XCTUnwrap(records(in: dir).first))
        chmod(file, 0)

        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper(autoStart: true)])
        manager.removeDeadProcessRecords()
        manager.startAutoStartServices()
        manager.register([sleeper(autoStart: true)])
        manager.handleAppWillTerminate()

        XCTAssertEqual(manager.services[0].state, .stopped)
        XCTAssertNotNil(manager.services[0].recordProblem)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file))
    }

    func testServiceThatCannotBeRecordedIsNotLeftRunning() async throws {
        let dir = try makePIDDirectory()
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper(autoStart: true)])
        chmod(dir, 0o500)
        defer { chmod(dir, 0o700) }

        manager.startAutoStartServices()

        let stopped = await waitForState(manager.services[0], timeout: 20) { $0 == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertNotNil(manager.services[0].recordProblem)
    }

    // PID 1 is always there and never ours to signal.
    func testProcessThatMayNotBeSignalledIsNeitherAdoptedNorForgotten() throws {
        let dir = try makePIDDirectory()
        try "1".write(toFile: dir + "/Test Service.pid", atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper(autoStart: true)])
        manager.removeDeadProcessRecords()
        manager.startAutoStartServices()

        XCTAssertEqual(manager.services[0].state, .stopped)
        XCTAssertNotNil(manager.services[0].recordProblem)
        XCTAssertEqual(try records(in: dir), ["Test Service.pid"])
    }

    // Say, a record from before a reboot, whose PID now belongs to the system.
    func testReusedPIDOfASystemProcessDoesNotBlockAutoStart() async throws {
        let dir = try makePIDDirectory()
        var first: ServiceManager? = ServiceManager(pidDirectory: dir)
        first?.register([sleeper()])
        first?.services[0].pid = getpid()
        try await crash(&first, in: dir)
        let file = dir + "/" + (try XCTUnwrap(records(in: dir).first))
        try "1\n1\n0".write(toFile: file, atomically: true, encoding: .utf8)

        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper(autoStart: true)])
        defer { manager.services[0].stop() }
        manager.removeDeadProcessRecords()
        manager.startAutoStartServices()

        XCTAssertNil(manager.services[0].recordProblem)
        XCTAssertEqual(manager.services[0].state, .running)
    }

    func testSecondCopyRemembersItsOwnKeepAliveServiceOnQuit() throws {
        let dir = try makePIDDirectory()
        let first = ServiceManager(pidDirectory: dir)
        first.register([])
        let second = ServiceManager(pidDirectory: dir)
        second.register([sleeper()])
        second.start(second.services[0])
        defer { second.services[0].stop() }
        XCTAssertEqual(try records(in: dir), [])

        second.handleAppWillTerminate()

        XCTAssertEqual(try records(in: dir).count, 1)
    }

    // Possible after going back to an older version for a while.
    func testOlderVersionFileAboutAnotherProcessIsKept() async throws {
        let dir = try makePIDDirectory()
        let original = try await leaveRunning(sleeper(), in: dir)
        defer { original.stop() }
        let other = try spawn()
        try "\(other.processIdentifier)".write(toFile: dir + "/Test Service.pid", atomically: true, encoding: .utf8)

        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper()])

        XCTAssertEqual(manager.services[0].pid, original.pid)
        XCTAssertTrue(try records(in: dir).contains("Test Service.pid"))
    }

    func testSecondCopyLeavesProcessesOfTheFirstAlone() throws {
        let dir = try makePIDDirectory()
        let first = ServiceManager(pidDirectory: dir)
        first.register([sleeper()])
        first.start(first.services[0])
        defer { first.services[0].stop() }

        let second = ServiceManager(pidDirectory: dir)
        second.register([sleeper()])
        second.removeDeadProcessRecords()
        second.handleAppWillTerminate()

        XCTAssertEqual(second.services[0].state, .stopped)
        XCTAssertEqual(try records(in: dir).count, 1)
    }

    // stop() has to see the process out even though nothing lists it any more.
    func testRemovedServiceIsKilledEvenIfItIgnoresSIGTERM() async throws {
        let dir = try makePIDDirectory()
        let process = try spawn("trap '' TERM; while :; do /bin/sleep 0.2; done")
        try await Task.sleep(nanoseconds: 300_000_000) // let it set the trap
        try "\(process.processIdentifier)".write(toFile: dir + "/Test Service.pid", atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper()])
        let service = manager.services[0]
        XCTAssertEqual(service.pid, process.processIdentifier)

        manager.register([])
        XCTAssertTrue(process.isRunning)
        XCTAssertEqual(try records(in: dir).count, 1, "still running, so still on record")

        // Config is back before the process is gone: same service, one owner
        manager.register([sleeper()])
        XCTAssertTrue(manager.services[0] === service)
        manager.register([])

        let deadline = Date().addingTimeInterval(15)
        while process.isRunning, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertFalse(process.isRunning)
        let stopped = await waitForState(service, timeout: 5) { $0 == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(try records(in: dir), [])
    }

    // "API/Dev" is not a usable file name, and "../x" would escape the directory.
    func testServiceNamesThatLookLikePathsStayInsidePIDDirectory() async throws {
        for name in ["API/Dev", "../outside", String(repeating: "long", count: 100)] {
            let dir = try makePIDDirectory()
            let original = try await leaveRunning(sleeper(name), in: dir)
            defer { original.stop() }
            XCTAssertEqual(try records(in: dir).count, 1, name)

            let relaunched = ServiceManager(pidDirectory: dir)
            relaunched.register([sleeper(name)])
            XCTAssertNotNil(relaunched.services[0].pid, name)
            XCTAssertEqual(relaunched.services[0].pid, original.pid, name)
        }
    }

    func testChangingCaseOfNameKeepsRunningService() async throws {
        let dir = try makePIDDirectory()
        let original = try await leaveRunning(sleeper("Proxy"), in: dir)
        defer { original.stop() }
        let manager = ServiceManager(pidDirectory: dir)

        manager.register([sleeper("proxy")])
        let service = manager.services[0]
        XCTAssertEqual(service.pid, original.pid)

        manager.register([sleeper("PROXY")])
        XCTAssertTrue(manager.services[0] === service)
        XCTAssertEqual(service.state, .running)
        XCTAssertEqual(try records(in: dir).count, 1)
    }

    // Distinct names, but the same file name to APFS.
    func testNamesTheFileSystemConsidersEqualKeepSeparateRecords() async throws {
        let dir = try makePIDDirectory()
        let processes = [try spawn(), try spawn()]
        var first: ServiceManager? = ServiceManager(pidDirectory: dir)
        first?.register([sleeper("Straße"), sleeper("Strasse")])
        for (service, process) in zip(first?.services ?? [], processes) { service.pid = process.processIdentifier }
        try await crash(&first, in: dir)

        let second = ServiceManager(pidDirectory: dir)
        second.register([sleeper("Straße"), sleeper("Strasse")])

        XCTAssertEqual(second.services.map(\.pid), processes.map(\.processIdentifier))
    }

    // The recorded process is gone and macOS gave its PID to another one.
    func testReusedPIDIsNotAdopted() async throws {
        let dir = try makePIDDirectory()
        var first: ServiceManager? = ServiceManager(pidDirectory: dir)
        first?.register([sleeper()])
        first?.services[0].pid = getpid()
        try await crash(&first, in: dir)
        let file = dir + "/" + (try XCTUnwrap(records(in: dir).first))
        try "\(getpid())\n1\n0".write(toFile: file, atomically: true, encoding: .utf8)

        let second = ServiceManager(pidDirectory: dir)
        second.register([sleeper()])
        second.removeDeadProcessRecords()

        XCTAssertEqual(second.services[0].state, .stopped)
        XCTAssertNil(second.services[0].pid)
        XCTAssertEqual(try records(in: dir), [])
    }

    // Disabled at launch, enabled later in the same session.
    func testSurvivingProcessIsAdoptedWhenConfigComesBack() async throws {
        let dir = try makePIDDirectory()
        let original = try await leaveRunning(sleeper(), in: dir)
        defer { original.stop() }
        let manager = ServiceManager(pidDirectory: dir)

        manager.register([])
        manager.removeDeadProcessRecords()
        manager.register([sleeper()])
        manager.register([sleeper()])

        XCTAssertNotNil(manager.services[0].pid)
        XCTAssertEqual(manager.services[0].pid, original.pid)
        XCTAssertEqual(try records(in: dir).count, 1)
    }

    func testCleanupLeavesDirectoriesAlone() throws {
        let dir = try makePIDDirectory()
        try FileManager.default.createDirectory(atPath: dir + "/mine.pid", withIntermediateDirectories: true)

        ServiceManager(pidDirectory: dir).removeDeadProcessRecords()

        XCTAssertEqual(try records(in: dir), ["mine.pid"])
    }

    // MARK: - ".pid" files of Exmen <= 1.3.2: PID only, name used verbatim

    private func adoptedPID(name: String, fileName: String, content: String, written: Date? = nil) throws -> Int32? {
        let dir = try makePIDDirectory()
        let file = dir + "/" + fileName
        try content.write(toFile: file, atomically: true, encoding: .utf8)
        if let written {
            try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file)
        }
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([sleeper(name)])
        if manager.services[0].pid != nil {
            XCTAssertEqual(try records(in: dir).filter { $0.hasSuffix(".pid") }, [], "replaced by the new record")
        }
        return manager.services[0].pid
    }

    func testOlderVersionFileReconnectsIgnoringCase() throws {
        let process = try spawn()
        let pid = process.processIdentifier
        for (name, fileName) in [("CLIProxy · noomz (pi profile)", "CLIProxy · noomz (pi profile).pid"), ("proxy", "Proxy.pid")] {
            XCTAssertEqual(try adoptedPID(name: name, fileName: fileName, content: "\(pid)"), pid, name)
        }
        // Belongs to that very name, not to one it might be an escape of
        XCTAssertNil(try adoptedPID(name: "Api/Dev", fileName: "Api%2FDev.pid", content: "\(pid)"))
    }

    // Such a file cannot be about a process younger than the file itself.
    func testOlderVersionFileWithReusedPIDIsNotAdopted() throws {
        let before = Date()
        let process = try spawn()
        XCTAssertNil(try adoptedPID(
            name: "Test Service", fileName: "Test Service.pid",
            content: "\(process.processIdentifier)", written: before
        ))
    }

    func testMalformedOlderVersionFileIsNotAdopted() throws {
        let process = try spawn()
        XCTAssertNil(try adoptedPID(
            name: "Test Service", fileName: "Test Service.pid",
            content: "bad\n\(process.processIdentifier)"
        ))
    }

    // MARK: - Second copy of Exmen

    func testOnlyOneRunningCopyAutoStarts() async throws {
        let dir = try makePIDDirectory()
        let action = makeServiceAction(command: "/bin/sleep", args: ["30"], autoStart: true)
        var first: ServiceManager? = ServiceManager(pidDirectory: dir)
        first?.register([action])
        first?.startAutoStartServices()
        let running = try XCTUnwrap(first?.services[0])
        XCTAssertEqual(running.state, .running)

        let second = ServiceManager(pidDirectory: dir)
        second.register([action])
        second.startAutoStartServices()
        XCTAssertEqual(second.services[0].state, .stopped)
        XCTAssertEqual(second.autoStartProblem?.contains("Another copy"), true)

        // The service is still running here: it must not hold the lock.
        try await crash(&first, in: dir)
        let third = ServiceManager(pidDirectory: dir)
        third.register([action])
        third.startAutoStartServices()
        XCTAssertEqual(third.services[0].state, .running)
        XCTAssertEqual(running.state, .running)

        running.stop()
        third.services[0].stop()
    }

    func testNothingAutoStartsWhenLockCannotBeOpened() throws {
        let dir = try makePIDDirectory()
        try FileManager.default.createDirectory(atPath: dir + "/auto-start.lock", withIntermediateDirectories: true)
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([makeServiceAction(command: "/bin/sleep", args: ["30"], autoStart: true)])

        manager.startAutoStartServices()

        XCTAssertEqual(manager.services[0].state, .stopped)
        XCTAssertEqual(manager.autoStartProblem?.contains("cannot open"), true)
    }

    // MARK: - Global config

    func testDisabledAndOrderIgnoreCaseForServicesAndTiesFollowFileName() throws {
        let dir = try makePIDDirectory()
        for (file, name) in [("c", "Third"), ("b", "Second"), ("a", "proxy"), ("d", "First")] {
            try "name = \"\(name)\"\ntype = \"service\"\n[service]\ncommand = \"/bin/echo\"\n"
                .write(toFile: dir + "/\(file).toml", atomically: true, encoding: .utf8)
        }
        let configs = ConfigLoader(configDirectory: dir).loadAllConfigs()

        let arranged = ActionService.arrange(configs, globalConfig: GlobalConfig(order: ["FIRST"], disabled: ["Proxy"]))

        XCTAssertEqual(arranged.map(\.name), ["First", "Second", "Third"])
    }

    func testBrokenGlobalConfigIsAnErrorButMissingOneIsNot() throws {
        let dir = try makePIDDirectory()
        let loader = ConfigLoader(configDirectory: dir + "/actions")
        XCTAssertNil(try loader.loadGlobalConfig())

        try "disabled = [".write(toFile: loader.globalConfigPath, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try loader.loadGlobalConfig())

        // A symlink to a file that is not there
        try FileManager.default.removeItem(atPath: loader.globalConfigPath)
        try FileManager.default.createSymbolicLink(atPath: loader.globalConfigPath, withDestinationPath: dir + "/gone.toml")
        XCTAssertThrowsError(try loader.loadGlobalConfig())
    }

    // MARK: - Duplicate names

    func testDuplicateNameIsReportedAndRunningServiceSurvivesReload() throws {
        let manager = ServiceManager(pidDirectory: try makePIDDirectory())
        let actions = ["Dup", "dup"].map {
            makeServiceAction(name: $0, command: "/bin/sleep", args: ["60"], autoStart: true)
        }
        manager.register(actions)
        manager.startAutoStartServices()
        let running = manager.services[0]
        defer { running.stop() }

        manager.register(actions)

        XCTAssertEqual(manager.services.count, 1)
        XCTAssertTrue(manager.services[0] === running)
        XCTAssertEqual(running.state, .running)
        XCTAssertEqual(manager.duplicateNames, ["dup"])
    }

    // MARK: - Working directory

    // A bundled .app runs with cwd `/`. Inheriting that meant any service
    // keeping state relative to the working directory failed to start with no
    // explanation, which surfaced as a crash loop.
    func testWorkingDirDefaultsToHomeNotFilesystemRoot() {
        let config = ServiceConfig(
            command: "/bin/echo", args: nil, restart: nil,
            max_restarts: nil, keep_alive: nil, auto_start: nil, working_dir: nil, env: nil
        )

        XCTAssertEqual(config.resolvedWorkingDir, NSHomeDirectory())
        XCTAssertNotEqual(config.resolvedWorkingDir, "/")
    }

    func testExplicitWorkingDirIsTildeExpanded() {
        let config = ServiceConfig(
            command: "/bin/echo", args: nil, restart: nil,
            max_restarts: nil, keep_alive: nil, auto_start: nil, working_dir: "~/Documents", env: nil
        )

        XCTAssertEqual(config.resolvedWorkingDir, NSHomeDirectory() + "/Documents")
    }

    // MARK: - Restart budget bounds a crash loop

    // /bin/echo exits ~instantly. With restart = "always" the supervisor must
    // spend its budget and park at .crashed. Before the fix, start() reset the
    // counter on every attempt, so max_restarts was unreachable and this
    // respawned about once a second forever.
    func testInstantlyExitingServiceStopsRestartingAfterBudget() async throws {
        let service = ManagedService(
            action: makeServiceAction(restart: .always, maxRestarts: 2)
        )

        service.start()

        let settled = await waitForState(service, timeout: 40) { $0 == .crashed }

        XCTAssertTrue(
            settled,
            "service still cycling in \(service.state) — restart budget is not bounding the loop"
        )
        XCTAssertNotNil(service.lastError, "giving up must be explained, not silent")

        service.stop()
    }

    // A service that exits immediately should be told why, including the hint
    // about launcher scripts that background the real daemon.
    func testImmediateExitExplainsLauncherScriptPitfall() async throws {
        let service = ManagedService(
            action: makeServiceAction(restart: .always, maxRestarts: 1)
        )

        service.start()
        _ = await waitForState(service, timeout: 40) { $0 == .crashed }

        let message = try XCTUnwrap(service.lastError)
        XCTAssertTrue(
            message.contains("exits immediately"),
            "expected an immediate-exit diagnostic, got: \(message)"
        )
        XCTAssertTrue(
            message.contains("gave up after 1 restart attempt"),
            "expected the give-up reason, got: \(message)"
        )

        service.stop()
    }

    // restart = "never" must not respawn at all.
    func testRestartPolicyNeverDoesNotRespawn() async throws {
        let service = ManagedService(
            action: makeServiceAction(restart: .never)
        )

        service.start()

        let settled = await waitForState(service, timeout: 20) { !$0.isActive }

        XCTAssertTrue(settled, "service stuck in \(service.state) with restart = never")
        service.stop()
    }

    // MARK: - Polling helper

    /// Poll `service.state` until `predicate` holds or `timeout` elapses.
    /// Returns whether the predicate was satisfied.
    private func waitForState(
        _ service: ManagedService,
        timeout: TimeInterval,
        until predicate: (ServiceState) -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(service.state) { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return predicate(service.state)
    }
}
