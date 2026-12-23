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

    func testLaunchStartsOnlyAutoStartServices() {
        let manager = ServiceManager()
        manager.register([
            makeServiceAction(name: "Auto", command: "/bin/sleep", args: ["30"], autoStart: true),
            makeServiceAction(name: "Off", command: "/bin/sleep", args: ["30"], autoStart: false),
            makeServiceAction(name: "Unset", command: "/bin/sleep", args: ["30"])
        ])
        defer { manager.services.forEach { $0.stop() } }

        manager.startAutoStartServices()

        XCTAssertEqual(manager.services.map(\.state), [.running, .stopped, .stopped])
    }

    func testAutoStartLeavesReconnectedServiceAlone() {
        let manager = ServiceManager()
        manager.register([makeServiceAction(command: "/bin/sleep", args: ["30"], autoStart: true)])
        let service = manager.services[0]
        service.state = .running

        manager.startAutoStartServices()

        XCTAssertNil(service.terminalView, "must not launch a second process")
    }

    func testReloadDoesNotStartAutoStartService() {
        let manager = ServiceManager()
        let action = makeServiceAction(autoStart: true)
        manager.register([action])
        manager.register([action])

        XCTAssertEqual(manager.services.map(\.state), [.stopped])
    }

    // MARK: - keep_alive PID files

    private func makePIDDirectory() throws -> String {
        let dir = NSTemporaryDirectory() + "exmen-pids-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir
    }

    // The first manager never runs handleAppWillTerminate, as in a crash.
    func testServiceSurvivingCrashIsReconnectedNotStartedAgain() async throws {
        let dir = try makePIDDirectory()
        let action = makeServiceAction(command: "/bin/sleep", args: ["60"], autoStart: true, keepAlive: true)
        let crashed = ServiceManager(pidDirectory: dir)
        crashed.register([action])
        crashed.startAutoStartServices()
        let original = crashed.services[0]
        let pid = try XCTUnwrap(original.pid)

        let relaunched = ServiceManager(pidDirectory: dir)
        relaunched.register([action])
        relaunched.startAutoStartServices()

        XCTAssertEqual(relaunched.services[0].pid, pid)
        XCTAssertNil(relaunched.services[0].terminalView, "must not launch a second process")

        original.stop()
        let stopped = await waitForState(original, timeout: 20) { $0 == .stopped }
        XCTAssertTrue(stopped)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir), [])
    }

    func testTestRunsDoNotUseTheRealPIDDirectory() {
        XCTAssertFalse(ServiceManager.defaultPIDDirectory.contains(".config/exmen"))
    }

    // "API/Dev" is not a usable file name, and "../x" would escape the directory.
    func testServiceNamesThatLookLikePathsStayInsidePIDDirectory() throws {
        for name in ["API/Dev", "../outside", String(repeating: "long", count: 100)] {
            let dir = try makePIDDirectory()
            let action = makeServiceAction(name: name, command: "/bin/sleep", args: ["60"], keepAlive: true)
            let first = ServiceManager(pidDirectory: dir)
            first.register([action])
            first.start(first.services[0])
            defer { first.services[0].stop() }

            let files = try FileManager.default.contentsOfDirectory(atPath: dir)
            XCTAssertEqual(files.filter { $0.hasSuffix(".process") }.count, 1, name)

            let second = ServiceManager(pidDirectory: dir)
            second.register([action])
            XCTAssertEqual(second.services[0].pid, first.services[0].pid, name)
        }
    }

    func testChangingCaseOfNameKeepsRunningService() throws {
        let dir = try makePIDDirectory()
        func action(_ name: String) -> Action {
            makeServiceAction(name: name, command: "/bin/sleep", args: ["60"], autoStart: true, keepAlive: true)
        }
        let first = ServiceManager(pidDirectory: dir)
        first.register([action("Proxy")])
        first.startAutoStartServices()
        let running = first.services[0]
        defer { running.stop() }

        first.register([action("proxy")])
        XCTAssertTrue(first.services[0] === running)
        XCTAssertEqual(running.state, .running)

        let relaunched = ServiceManager(pidDirectory: dir)
        relaunched.register([action("PROXY")])
        XCTAssertEqual(relaunched.services[0].pid, running.pid)
    }

    func testReusedPIDIsNotAdopted() throws {
        let dir = try makePIDDirectory()
        let file = try recordFile(in: dir, for: makeServiceAction(keepAlive: true))
        try "\(getpid())\n1\n0".write(toFile: file, atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([makeServiceAction(keepAlive: true)])

        XCTAssertEqual(manager.services[0].state, .stopped)
        XCTAssertNil(manager.services[0].pid)
        manager.removeDeadProcessRecords()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file))
    }

    /// Where a manager keeps the record of `action`, found by running it.
    private func recordFile(in dir: String, for action: Action) throws -> String {
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([action])
        manager.services[0].pid = getpid()
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: dir).first)
        manager.services[0].pid = nil
        return dir + "/" + file
    }

    private func spawnSleep() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        addTeardownBlock { process.terminate() }
        return process
    }

    // PID-only files cannot name a process younger than the file itself.
    func testOlderVersionFileWithReusedPIDIsNotAdopted() throws {
        let dir = try makePIDDirectory()
        let process = try spawnSleep()
        let file = dir + "/Test Service.pid"
        try "\(process.processIdentifier)".write(toFile: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file)
        let manager = ServiceManager(pidDirectory: dir)

        manager.register([makeServiceAction(keepAlive: true)])

        XCTAssertEqual(manager.services[0].state, .stopped)
    }

    // An old "Api%2FDev.pid" belongs to that name, not to "Api/Dev".
    func testOlderVersionFileIsNotMistakenForEscapedName() throws {
        let dir = try makePIDDirectory()
        let process = try spawnSleep()
        try "\(process.processIdentifier)".write(toFile: dir + "/Api%2FDev.pid", atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)

        manager.register(["Api/Dev", "Api%2FDev"].map { makeServiceAction(name: $0, keepAlive: true) })

        XCTAssertNil(manager.services[0].pid)
        XCTAssertEqual(manager.services[1].pid, process.processIdentifier)
    }

    // Distinct names, but the same file name to APFS.
    func testNamesTheFileSystemConsidersEqualKeepSeparateRecords() throws {
        let dir = try makePIDDirectory()
        let actions = ["Straße", "Strasse"].map { makeServiceAction(name: $0, keepAlive: true) }
        let processes = [try spawnSleep(), try spawnSleep()]
        let first = ServiceManager(pidDirectory: dir)
        first.register(actions)
        for (service, process) in zip(first.services, processes) { service.pid = process.processIdentifier }

        let second = ServiceManager(pidDirectory: dir)
        second.register(actions)

        XCTAssertEqual(second.services.map(\.pid), processes.map(\.processIdentifier))
    }

    func testCleanupLeavesDirectoriesAlone() throws {
        let dir = try makePIDDirectory()
        try FileManager.default.createDirectory(atPath: dir + "/mine.pid", withIntermediateDirectories: true)

        ServiceManager(pidDirectory: dir).removeDeadProcessRecords()

        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/mine.pid"))
    }

    func testMalformedOlderVersionFileIsNotAdopted() throws {
        let dir = try makePIDDirectory()
        let process = try spawnSleep()
        try "bad\n\(process.processIdentifier)".write(toFile: dir + "/Test Service.pid", atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)

        manager.register([makeServiceAction(keepAlive: true)])

        XCTAssertNil(manager.services[0].pid)
    }

    // The PID now belongs to someone else, which the liveness poll has not seen.
    func testReloadKeepsOriginalProcessIdentity() throws {
        let dir = try makePIDDirectory()
        let action = makeServiceAction(keepAlive: true)
        let first = ServiceManager(pidDirectory: dir)
        first.register([action])
        first.services[0].pid = getpid()
        first.services[0].processStart = timeval(tv_sec: 1, tv_usec: 0)

        first.register([action])

        let second = ServiceManager(pidDirectory: dir)
        second.register([action])
        XCTAssertNil(second.services[0].pid)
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

    // Disabled at launch, enabled later in the same session.
    func testSurvivingProcessIsAdoptedWhenConfigComesBack() throws {
        let dir = try makePIDDirectory()
        let action = makeServiceAction(command: "/bin/sleep", args: ["60"], keepAlive: true)
        let first = ServiceManager(pidDirectory: dir)
        first.register([action])
        first.start(first.services[0])
        defer { first.services[0].stop() }

        let second = ServiceManager(pidDirectory: dir)
        second.register([])
        second.removeDeadProcessRecords()
        second.register([action])
        second.register([action])

        XCTAssertEqual(second.services[0].pid, first.services[0].pid)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).count, 1)
    }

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

    // Written by Exmen <= 1.3.2: PID only, name used verbatim.
    func testPIDFileFromOlderVersionStillReconnects() throws {
        let name = "CLIProxy · noomz (pi profile)"
        let dir = try makePIDDirectory()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer { process.terminate() }
        try "\(process.processIdentifier)".write(toFile: dir + "/\(name).pid", atomically: true, encoding: .utf8)
        let manager = ServiceManager(pidDirectory: dir)
        manager.register([makeServiceAction(name: name, keepAlive: true)])

        XCTAssertEqual(manager.services[0].pid, process.processIdentifier)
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
