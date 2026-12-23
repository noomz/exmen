import Foundation
import SwiftUI

/// Main service for managing actions
/// Loads from config files and watches for changes
@MainActor
class ActionService: ObservableObject {
    static let shared = ActionService()

    @Published var actions: [Action] = []
    @Published var isLoading = false
    @Published var lastError: String?

    private let configLoader = ConfigLoader.shared
    private var actionsWatcher: DirectoryWatcher?
    private var configWatcher: DirectoryWatcher?

    private init() {}

    /// Initialize the service - load actions and start watching
    func initialize() {
        // Ensure config directory exists
        _ = configLoader.ensureConfigDirectory()

        // Load initial actions
        loadActions()

        // Start watching for changes
        startWatching()
    }

    /// Load actions from config files
    func loadActions() {
        isLoading = true
        lastError = nil

        let configs = configLoader.loadAllConfigs()
        var globalConfig: GlobalConfig?
        do {
            globalConfig = try configLoader.loadGlobalConfig()
        } catch {
            print("Failed to load \(configLoader.globalConfigPath): \(error)")
            lastError = "config.toml could not be read, so its order and disabled lists are ignored and no service starts automatically."
        }

        if configs.isEmpty {
            // Fall back to sample actions if no configs found
            actions = Action.samples
            print("ActionService: No configs found, using sample actions")
        } else {
            let allActions = Self.arrange(configs, globalConfig: globalConfig).map { Action(from: $0) }
            let regularActions = allActions.filter { !$0.isService }
            let serviceActions = allActions.filter { $0.isService }

            actions = regularActions
            ServiceManager.shared.register(serviceActions)
            print("ActionService: Loaded \(regularActions.count) actions and \(serviceActions.count) services from config")
        }

        isLoading = false

        // Start status polling for actions with hooks
        StatusPoller.shared.startPolling(for: self)
    }

    /// Drop disabled configs and sort by the configured order. Service names
    /// ignore case here as they do in ServiceManager; action names do not.
    static func arrange(_ configs: [ActionConfig], globalConfig: GlobalConfig?) -> [ActionConfig] {
        func matches(_ config: ActionConfig, _ name: String) -> Bool {
            config.isService
                ? ServiceManager.identity(config.name) == ServiceManager.identity(name)
                : config.name == name
        }
        let disabled = globalConfig?.disabled ?? []
        let order = globalConfig?.order ?? []

        return configs
            .filter { config in !disabled.contains { matches(config, $0) } }
            .enumerated()
            .map { file, config in
                (rank: order.firstIndex { matches(config, $0) } ?? Int.max, file: file, config: config)
            }
            // Ties keep file order; sorting by rank alone does not promise that.
            .sorted { ($0.rank, $0.file) < ($1.rank, $1.file) }
            .map(\.config)
    }

    /// Apply a hook update to a specific action
    func applyHookUpdate(_ update: HookUpdate, to actionId: UUID) {
        guard let index = actions.firstIndex(where: { $0.id == actionId }) else {
            return
        }
        actions[index].applyHookUpdate(update)
    }

    /// Apply hook update from script result
    func processScriptResult(_ result: ScriptResult, for action: Action) -> (cleanOutput: String, updates: HookUpdate) {
        guard action.hookConfig?.shouldParseOutput ?? true else {
            return (result.output, HookUpdate())
        }

        let parsed = HookParser.shared.parse(result.output)

        if parsed.updates.hasUpdates {
            applyHookUpdate(parsed.updates, to: action.id)
        }

        return parsed
    }

    /// Start watching the config directory for changes
    func startWatching() {
        // Watch actions directory
        actionsWatcher = DirectoryWatcher(
            path: configLoader.configDirectory
        ) { [weak self] in
            print("ActionService: Actions directory changed, reloading...")
            self?.loadActions()
        }

        if actionsWatcher?.start() == false {
            print("ActionService: Could not start actions directory watcher")
        }

        // Watch parent directory for config.toml changes
        configWatcher = DirectoryWatcher(
            path: configLoader.parentConfigDirectory
        ) { [weak self] in
            print("ActionService: Config directory changed, reloading...")
            self?.loadActions()
        }

        if configWatcher?.start() == false {
            print("ActionService: Could not start config directory watcher")
        }
    }

    /// Stop watching for changes
    func stopWatching() {
        actionsWatcher?.stop()
        actionsWatcher = nil
        configWatcher?.stop()
        configWatcher = nil
        StatusPoller.shared.stopAll()
    }

    /// Manually trigger a reload
    func refresh() {
        loadActions()
    }
}
