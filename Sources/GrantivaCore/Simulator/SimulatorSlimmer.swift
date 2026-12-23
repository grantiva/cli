import Foundation

/// Reduces the memory use of a booted simulator with the `simslim` tool.
///
/// `simslim` turns off background daemons that a test does not need, such as
/// Siri, Spotlight, and iCloud. A slim simulator uses about one third of the
/// memory of a stock simulator, so more simulators fit on one Mac.
///
/// Slimming is best effort. A missing tool, a failed command, or a command that
/// does not return never fails a boot.
public struct SimulatorSlimmer: Sendable {
    public static let live = SimulatorSlimmer()
    /// Never slims. Tests with a scripted `simctl` use it, so they do not run the real tool.
    static let disabled = SimulatorSlimmer(environment: [modeVariable: "off"], executableCandidates: [])

    /// Controls which simulators Grantiva slims.
    public enum Mode: String, Sendable, Equatable {
        /// Slim only simulators that Grantiva created. This is the default.
        case created
        /// Slim every simulator that Grantiva boots.
        case always
        /// Never slim.
        case off
    }

    /// The environment variable that selects the `Mode`.
    public static let modeVariable = "GRANTIVA_SIMULATOR_SLIM"
    /// The environment variable with a comma-separated list of categories to keep enabled.
    public static let exceptVariable = "GRANTIVA_SIMULATOR_SLIM_EXCEPT"

    private let environment: [String: String]
    private let executableCandidates: [String]
    private let timeout: TimeInterval
    private let pollInterval: TimeInterval

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        executableCandidates: [String] = ["/opt/homebrew/bin/simslim", "/usr/local/bin/simslim"],
        timeout: TimeInterval = 120,
        pollInterval: TimeInterval = 0.2
    ) {
        self.environment = environment
        self.executableCandidates = executableCandidates
        self.timeout = timeout
        self.pollInterval = pollInterval
    }

    public var mode: Mode {
        Self.parseMode(environment[Self.modeVariable])
    }

    /// Reads the mode. An unknown value selects the default, so a typo never turns slimming on for every device.
    static func parseMode(_ raw: String?) -> Mode {
        guard let raw else { return .created }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "always", "all", "1", "true", "on": return .always
        case "off", "never", "0", "false", "no": return .off
        default: return .created
        }
    }

    /// Returns `true` if a simulator must be slimmed under `mode`.
    static func shouldSlim(mode: Mode, createdByGrantiva: Bool) -> Bool {
        switch mode {
        case .off: return false
        case .created: return createdByGrantiva
        case .always: return true
        }
    }

    /// Builds the `simslim` arguments for one simulator.
    ///
    /// `--no-reboot` slims the current boot session, so the boot does not need a second restart.
    static func arguments(udid: String, except: String?) -> [String] {
        var arguments = ["on", udid, "--no-reboot"]
        let categories = (except ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if !categories.isEmpty {
            arguments += ["--except", categories.joined(separator: ",")]
        }
        return arguments
    }

    /// Finds the `simslim` executable. Returns `nil` if it is not installed.
    ///
    /// Grantiva runs commands under a non-login shell, so the Homebrew prefix may be absent from `PATH`.
    /// The search checks the known Homebrew locations first and then `PATH`.
    public func executablePath() -> String? {
        let fileManager = FileManager.default
        let pathDirectories = (environment["PATH"] ?? "")
            .split(separator: ":")
            .map { "\($0)/simslim" }
        return (executableCandidates + pathDirectories).first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// The default simulator limit when slimming is active: `simslim` is installed and the mode is not `off`.
    public static let slimDefaultMaximum = 8

    /// Returns `true` if Grantiva can slim simulators on this host.
    public var isActive: Bool {
        mode != .off && executablePath() != nil
    }

    /// Slims `udid` if the mode and the provenance of the simulator allow it.
    /// Returns `true` if the simulator is now slim.
    @discardableResult
    public func slimIfNeeded(
        udid: String,
        provenance: SimulatorProvenance = .live
    ) async -> Bool {
        let mode = self.mode
        guard mode != .off else { return false }
        let created = (try? provenance.contains(udid: udid)) ?? false
        guard Self.shouldSlim(mode: mode, createdByGrantiva: created) else { return false }
        guard let executable = executablePath() else {
            GrantivaLog.logger.debug("simslim is not installed. The simulator stays stock. Install it with: brew install mobai-app/tap/simslim")
            return false
        }
        let arguments = Self.arguments(udid: udid, except: environment[Self.exceptVariable])
        do {
            try await run(executable: executable, arguments: arguments)
            GrantivaLog.logger.debug("Slimmed simulator \(udid)")
            return true
        } catch {
            let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            GrantivaLog.logger.warning("Could not slim simulator \(udid). The run continues. \(reason)")
            return false
        }
    }

    /// Runs `simslim` and stops it after `timeout` seconds or when the task is cancelled.
    private func run(executable: String, arguments: [String]) async throws {
        let child = try LiveBootStatusChild.start(executable: executable, arguments: arguments)
        defer { child.terminate() }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let status = child.poll() {
                guard status == 0 else {
                    throw GrantivaError.commandFailed("simslim failed: \(child.output())", status)
                }
                return
            }
            guard Date() < deadline else {
                throw GrantivaError.commandFailed("simslim did not finish in \(Int(timeout)) seconds.", 1)
            }
            try await Task.sleep(for: .seconds(pollInterval))
        }
    }
}
