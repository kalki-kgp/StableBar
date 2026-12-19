import Foundation

enum LaunchCommand {
    case run(URL)
    case trigger(String, [String: String])
    case reload
    case validate(URL)
    case control(URL, RuntimeRequest)
    case packages(URL, String, URL?)
    /// Adds the snippets and quicklinks of a Raycast or Alfred export to the palette's.
    case importPalette(URL, file: URL, persist: Bool)
    case installFromStore(URL, String, String?)
    case buildSource(packages: URL, output: URL, previous: URL?, url: URL?, name: String?)
    case renderDocsImages(URL)
    case renderScenes(output: URL, scenes: [URL])
    case triage(URL, agent: TriageAgent?, model: String?, notes: URL?)
    case triageContext(URL)
    /// Run by a coding agent's hooks, not by hand: see `AgentHook`.
    case agentHook(URL, AgentKind)
    /// A session of a program without hooks: see `AgentHook.report`.
    case agentReport(URL, name: String, AgentHookEvent.Kind)
    case report(URL)
    case uninstall(removesConfiguration: Bool, showsMenuBar: Bool, confirmed: Bool)
    /// Started by Settings › Uninstall, not by hand: finishes the uninstall once the bar with this process ID has quit.
    case finishUninstall(pid_t)
    /// Run by the Homebrew cask's `uninstall` script, not by hand: see `HomebrewUninstall`.
    case homebrewUninstall
    /// Started by `--homebrew-uninstall`: once `brew` exits, uninstalls unless the app at this path is installed again.
    case finishHomebrewUninstall(brew: pid_t?, app: URL, showsMenuBar: Bool)
    /// A detached helper: wait for this bar to exit, then open the moved app with its original arguments.
    case finishApplicationMove(URL, pid_t)
    /// Started by each bar, not by hand: opens the bar again once it ends without quitting, see `CrashRelaunch`.
    case relaunchAfterCrash(URL)
    /// Started by the bar, not by hand: Settings in a process of its own, see `SettingsHost`.
    case settingsProcess(URL)
    case version
    case help

    static let configurationURL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/stablebar/config.json")
    static let reloadNotification = Notification.Name("com.stablebar.reload")
    static let usage = """
    Usage: StableBar [--config PATH]
           StableBar --validate [PATH]
           StableBar --trigger EVENT [KEY=VALUE ...]
           StableBar --reload
           StableBar [--config PATH] --customize
           StableBar [--config PATH] --query [ID]
           StableBar [--config PATH] --set ID JSON [--persist]
           StableBar [--config PATH] --add JSON | --remove ID | --reorder ID... [--persist]
           StableBar [--config PATH] --batch JSON_ARRAY [--persist]
           StableBar [--config PATH] --profile NAME|auto [--persist]
           StableBar [--config PATH] --import FILE [--persist]
           StableBar [--config PATH] --reset | --refresh ID | --popup ID | --focus
           StableBar [--config PATH] --popup ID --open [--duration SECONDS] | --popup [ID] --close
           StableBar [--config PATH] --status | --quit
           StableBar [--config PATH] --hide | --show | --toggle
           StableBar [--config PATH] --dock [ID] [--reveal | --tuck]
           StableBar [--config PATH] --palette [--open | --close | --clipboard]
           StableBar [--config PATH] --hud [RULE | --clear | --dismiss]
           StableBar [--config PATH] --shelf [--open | --close | --clear]
           StableBar [--config PATH] --reflex [--status] | --reflex ID [--on | --off | --auto | --toggle]
           StableBar [--config PATH] --sharing [on | off]
           StableBar [--config PATH] --packages | --inspect-package PATH | --install-package PATH|ID [--source SOURCE]
           StableBar --build-source PACKAGES OUT [--previous FILE] [--url URL --name NAME]
           StableBar [--config PATH] --enable-package ID VERSION [--persist]
           StableBar [--config PATH] --uninstall-package ID VERSION
           StableBar [--config PATH] triage [--agent claude|codex] [--model MODEL] [--notes FILE]
           StableBar [--config PATH] hook AGENT
           StableBar [--config PATH] agent NAME working|waiting|done|failed|ended [TEXT]
           StableBar [--config PATH] agent NAME ask TEXT
           StableBar [--config PATH] --report
           StableBar --uninstall [--remove-config] [--show-menu-bar] [--yes]
           StableBar --version
           StableBar --help
    """

    init(arguments: [String]) throws {
        var arguments = arguments
        var url = ProcessInfo.processInfo.environment["STABLEBAR_CONFIG"].map { URL(filePath: $0) } ?? Self.configurationURL
        let targeted = arguments.first == "--config"
        if arguments.first == "--config" {
            guard arguments.count >= 2 else { throw CommandFailure(message: Self.usage) }
            url = URL(filePath: (arguments[1] as NSString).expandingTildeInPath)
            arguments.removeFirst(2)
        }
        let persist = arguments.last == "--persist"
        if persist { arguments.removeLast() }
        func object(_ text: String) throws -> [String: ConfigurationValue] {
            try JSONDecoder().decode([String: ConfigurationValue].self, from: Data(text.utf8))
        }
        func batch(_ edits: [ConfigurationEdit]) -> LaunchCommand {
            .control(url, RuntimeRequest(action: .batch, edits: edits, persist: persist))
        }
        switch arguments.first {
        case nil:
            self = .run(url)
        case "--customize" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .customize))
        case "--query" where arguments.count <= 2:
            self = .control(url, RuntimeRequest(action: .query, id: arguments.count == 2 ? arguments[1] : nil))
        case "--set" where arguments.count == 3:
            self = batch([ConfigurationEdit(action: .set, id: arguments[1], properties: try object(arguments[2]))])
        case "--add" where arguments.count == 2:
            self = batch([ConfigurationEdit(action: .add, properties: try object(arguments[1]))])
        case "--remove" where arguments.count == 2:
            self = batch([ConfigurationEdit(action: .remove, id: arguments[1])])
        case "--reorder" where arguments.count >= 2:
            self = batch([ConfigurationEdit(action: .reorder, ids: Array(arguments.dropFirst()))])
        case "--batch" where arguments.count == 2:
            self = batch(try JSONDecoder().decode([ConfigurationEdit].self, from: Data(arguments[1].utf8)))
        case "--profile" where arguments.count == 2:
            self = batch([ConfigurationEdit(action: .profile, name: arguments[1] == "auto" ? nil : arguments[1])])
        case "--import" where arguments.count == 2:
            self = .importPalette(url, file: URL(filePath: (arguments[1] as NSString).expandingTildeInPath), persist: persist)
        case "--reset" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .reset))
        case "--refresh" where arguments.count == 2:
            self = .control(url, RuntimeRequest(action: .refresh, id: arguments[1]))
        case "--popup" where arguments == ["--popup", "--close"]:
            self = .control(url, RuntimeRequest(action: .closePopup))
        case "--popup" where arguments.count == 2:
            self = .control(url, RuntimeRequest(action: .popup, id: arguments[1]))
        case "--popup" where arguments.count == 3 && arguments[2] == "--close":
            self = .control(url, RuntimeRequest(action: .closePopup, id: arguments[1]))
        case "--popup" where arguments.count == 3 && arguments[2] == "--open":
            self = .control(url, RuntimeRequest(action: .openPopup, id: arguments[1]))
        case "--popup" where arguments.count == 5 && arguments[2] == "--open" && arguments[3] == "--duration":
            // JSON can't carry inf or nan; the bar checks the range.
            guard let seconds = Double(arguments[4]), seconds.isFinite else {
                throw CommandFailure(message: "--duration takes a number of seconds.")
            }
            self = .control(url, RuntimeRequest(action: .openPopup, id: arguments[1], duration: seconds))
        case "--focus" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .focus))
        case "--status" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .status))
        case "--quit" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .quit))
        case "--hide" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .hide))
        case "--show" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .show))
        case "--toggle" where arguments.count == 1:
            self = .control(url, RuntimeRequest(action: .toggle))
        case "--dock" where arguments.count <= 3:
            var rest = Array(arguments.dropFirst())
            let mode = rest.last.flatMap { ["--reveal": "reveal", "--tuck": "tuck"][$0] }
            if mode != nil { rest.removeLast() }
            guard rest.count <= 1, !(rest.first?.hasPrefix("--") ?? false), mode != "reveal" || !rest.isEmpty else {
                throw CommandFailure(message: Self.usage)
            }
            self = .control(url, RuntimeRequest(action: .dock, id: rest.first, mode: mode))
        case "--palette" where arguments.count <= 2:
            let modes = ["--open": "open", "--close": "close", "--clipboard": "clipboard"]
            guard arguments.count == 1 || modes[arguments[1]] != nil else { throw CommandFailure(message: Self.usage) }
            self = .control(url, RuntimeRequest(action: .palette, mode: arguments.dropFirst().first.flatMap { modes[$0] }))
        case "--hud" where arguments.count <= 2:
            let argument = arguments.dropFirst().first
            let mode = argument.flatMap { ["--clear": "clear", "--dismiss": "dismiss"][$0] }
            guard argument == nil || mode != nil || !argument!.hasPrefix("--") else { throw CommandFailure(message: Self.usage) }
            self = .control(url, RuntimeRequest(action: .hud, id: mode == nil ? argument : nil, mode: mode))
        case "--shelf" where arguments.count <= 2:
            let modes = ["--open": "open", "--close": "close", "--clear": "clear"]
            guard arguments.count == 1 || modes[arguments[1]] != nil else { throw CommandFailure(message: Self.usage) }
            self = .control(url, RuntimeRequest(action: .shelf, mode: arguments.dropFirst().first.flatMap { modes[$0] }))
        case "--reflex" where arguments.count <= 3:
            var rest = Array(arguments.dropFirst())
            let mode = rest.last.flatMap { ["--on": "on", "--off": "off", "--auto": "auto", "--toggle": "toggle", "--status": "status"][$0] }
            if mode != nil { rest.removeLast() }
            guard rest.count <= 1, !(rest.first?.hasPrefix("--") ?? false), rest.isEmpty ? mode == nil || mode == "status" : mode != "status" else {
                throw CommandFailure(message: Self.usage)
            }
            self = .control(url, RuntimeRequest(action: .reflex, id: rest.first, mode: rest.isEmpty ? nil : mode))
        case "--sharing" where arguments.count <= 2:
            let state = arguments.dropFirst().first
            guard state == nil || state == "on" || state == "off" else { throw CommandFailure(message: Self.usage) }
            self = .control(url, RuntimeRequest(action: .sharing, mode: state))
        case "--packages" where arguments.count == 1:
            self = .packages(url, "list", nil)
        case "--inspect-package" where arguments.count == 2:
            self = .packages(url, "inspect", URL(filePath: (arguments[1] as NSString).expandingTildeInPath))
        case "--install-package" where arguments.count == 2:
            let source = URL(filePath: (arguments[1] as NSString).expandingTildeInPath)
            self = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                ? .packages(url, "install", source) : .installFromStore(url, arguments[1], nil)
        case "--install-package" where arguments.count == 4 && arguments[2] == "--source":
            self = .installFromStore(url, arguments[1], arguments[3])
        case "--enable-package" where arguments.count == 3:
            self = batch([ConfigurationEdit(action: .package, properties: ["id": .string(arguments[1]), "version": .string(arguments[2]), "enabled": .bool(true)])])
        case "--uninstall-package" where arguments.count == 3:
            self = .control(url, RuntimeRequest(action: .uninstallPackage, id: arguments[1], version: arguments[2]))
        case "--build-source" where arguments.count >= 3:
            self = try Self.buildSource(Array(arguments.dropFirst()))
        case "--validate" where arguments.count <= 2:
            let url = arguments.count == 2 ? URL(filePath: (arguments[1] as NSString).expandingTildeInPath) : url
            self = .validate(url)
        case "--trigger" where arguments.count >= 2:
            guard !arguments[1].isEmpty else { throw CommandFailure(message: "An event name is required.") }
            var environment: [String: String] = [:]
            for argument in arguments.dropFirst(2) {
                let pair = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, pair[0].range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else {
                    throw CommandFailure(message: "Event data must use KEY=VALUE: \(argument)")
                }
                environment[String(pair[0])] = String(pair[1])
            }
            self = targeted ? .control(url, RuntimeRequest(action: .trigger, id: arguments[1], environment: environment))
                : .trigger(arguments[1], environment)
        case "--reload" where arguments.count == 1:
            self = targeted ? .control(url, RuntimeRequest(action: .reload)) : .reload
        case "--render-docs-images" where arguments.count == 2:
            self = .renderDocsImages(URL(filePath: (arguments[1] as NSString).expandingTildeInPath))
        case "--render-scenes" where arguments.count >= 3:
            let paths = arguments.dropFirst().map { URL(filePath: ($0 as NSString).expandingTildeInPath) }
            self = .renderScenes(output: paths[0], scenes: Array(paths.dropFirst()))
        case "triage":
            self = try Self.triage(url, Array(arguments.dropFirst()))
        case "hook" where arguments.count == 2:
            guard let agent = AgentKind(rawValue: arguments[1]) else {
                throw CommandFailure(message: "hook takes \(AgentKind.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            self = .agentHook(url, agent)
        case "agent" where (3...4).contains(arguments.count):
            self = .agentReport(url, name: arguments[1], try AgentHook.kind(status: arguments[2], text: arguments.count == 4 ? arguments[3] : nil))
        case "--triage-context" where arguments.count == 1:
            self = .triageContext(url)
        case "--report" where arguments.count == 1 && !persist:
            self = .report(url)
        case "--uninstall" where targeted:
            throw CommandFailure(message: "--uninstall removes StableBar for every configuration, so it doesn't take --config.")
        case "--uninstall":
            let options = Array(arguments.dropFirst())
            guard Set(options).count == options.count, options.allSatisfy(["--remove-config", "--show-menu-bar", "--yes"].contains) else {
                throw CommandFailure(message: Self.usage)
            }
            self = .uninstall(removesConfiguration: options.contains("--remove-config"), showsMenuBar: options.contains("--show-menu-bar"),
                              confirmed: options.contains("--yes"))
        case "--finish-uninstall" where arguments.count == 2 && !targeted:
            guard let bar = pid_t(arguments[1]), bar > 0 else { throw CommandFailure(message: Self.usage) }
            self = .finishUninstall(bar)
        case "--homebrew-uninstall" where arguments.count == 1 && !targeted:
            self = .homebrewUninstall
        case "--finish-homebrew-uninstall" where !targeted:
            var rest = arguments.dropFirst()
            let brew = rest.first.flatMap { pid_t($0) }
            if brew != nil { rest = rest.dropFirst() }
            let showsMenuBar = rest.last == "--show-menu-bar"
            if showsMenuBar { rest = rest.dropLast() }
            guard brew.map({ $0 > 0 }) ?? true, rest.count == 1, let app = rest.first, app.hasPrefix("/") else {
                throw CommandFailure(message: Self.usage)
            }
            self = .finishHomebrewUninstall(brew: brew, app: URL(filePath: app, directoryHint: .isDirectory), showsMenuBar: showsMenuBar)
        case "--finish-application-move" where arguments.count == 3 && !targeted:
            guard let bar = pid_t(arguments[2]), bar > 0 else { throw CommandFailure(message: Self.usage) }
            self = .finishApplicationMove(URL(filePath: arguments[1]), bar)
        case "--relaunch-after-crash" where arguments.count == 1:
            self = .relaunchAfterCrash(url)
        case "--settings-process" where arguments.count == 1:
            self = .settingsProcess(url)
        case "--version" where arguments.count == 1:
            self = .version
        case "--help" where arguments.count == 1:
            self = .help
        default:
            throw CommandFailure(message: Self.usage)
        }
        if persist {
            switch self {
            case let .control(_, request) where request.action == .batch: break
            case .importPalette: break
            default: throw CommandFailure(message: "--persist requires a configuration edit.")
            }
        }
    }

    /// `--agent`, `--model` and `--notes`, each at most once, in any order.
    private static func triage(_ url: URL, _ arguments: [String]) throws -> LaunchCommand {
        var options: [String: String] = [:]
        var rest = arguments[...]
        while let flag = rest.popFirst() {
            guard ["--agent", "--model", "--notes"].contains(flag), options[flag] == nil, let value = rest.popFirst() else {
                throw CommandFailure(message: Self.usage)
            }
            options[flag] = value
        }
        let agent = try options["--agent"].map { name in
            guard let agent = TriageAgent(rawValue: name) else { throw CommandFailure(message: "--agent takes claude or codex.") }
            return agent
        }
        return .triage(url, agent: agent, model: options["--model"], notes: options["--notes"].map { URL(filePath: $0) })
    }

    /// `PACKAGES OUT`, then `--previous FILE`, `--url URL` and `--name NAME` in any order. A join link needs both `--url` and `--name`.
    private static func buildSource(_ arguments: [String]) throws -> LaunchCommand {
        func path(_ text: String) -> URL { URL(filePath: (text as NSString).expandingTildeInPath) }
        var options: [String: String] = [:]
        var rest = arguments.dropFirst(2)
        while let flag = rest.popFirst() {
            guard ["--previous", "--url", "--name"].contains(flag), options[flag] == nil, let value = rest.popFirst() else {
                throw CommandFailure(message: Self.usage)
            }
            options[flag] = value
        }
        guard (options["--url"] == nil) == (options["--name"] == nil) else {
            throw CommandFailure(message: "--url and --name go together: the join link needs both.")
        }
        var url: URL?
        if let text = options["--url"], let name = options["--name"] {
            guard let parsed = URL(string: text) else { throw CommandFailure(message: "--url isn’t a URL.") }
            do {
                _ = try PackageSource.validated(id: "source", name: name, url: parsed)
            } catch PackageSourceError.emptyName {
                throw CommandFailure(message: "--name can’t be empty.")
            } catch PackageSourceError.insecureURL {
                throw CommandFailure(message: "--url needs an https URL.")
            } catch PackageSourceError.queryInURL {
                throw CommandFailure(message: "--url needs an index URL without ?query or #fragment.")
            } catch PackageSourceError.credentialsInURL {
                throw CommandFailure(message: "--url needs an index URL without a user name or password.")
            }
            url = parsed
        }
        return .buildSource(packages: path(arguments[0]), output: path(arguments[1]), previous: options["--previous"].map(path),
                            url: url, name: options["--name"]?.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
