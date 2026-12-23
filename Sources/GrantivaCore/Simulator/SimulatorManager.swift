import Foundation
import Logging

public struct SimulatorManager: Sendable, Decodable {
    public static let live = SimulatorManager()

    private let execute: @Sendable (String) async throws -> String
    private let capacity: SimulatorCapacity
    private let provenance: SimulatorProvenance
    /// The runner base (`GRANTIVA_RUNNER_HOME`); per-simulator runner homes
    /// live at `<runnerHome>/versions/<runner version>/devices/<udid>`.
    private let runnerHome: String
    /// Spawns `simctl bootstatus <udid> -b`.
    private let startBootStatus: @Sendable (String) throws -> BootStatusChild
    /// The bound on a boot's bootstatus wait (IOS-015).
    private let bootWait: SimulatorBootWait
    /// Spawns `xcrun simctl <arguments>` for a bounded `simctl list`; nil runs
    /// list calls through `execute` (the test seam's scripted `simctl`).
    private let startList: (@Sendable ([String]) throws -> SimctlListChild)?
    /// The bound on each `simctl list` call.
    private let listBound: SimctlListBound
    /// Reduces the memory use of a simulator after its boot.
    private let slimmer: SimulatorSlimmer

    public init() {
        self.init(
            execute: { try await shell($0) },
            startBootStatus: { try LiveBootStatusChild.start(udid: $0) },
            bootWait: SimulatorBootWait(),
            startList: { try LiveBootStatusChild.startSimctl($0) },
            listBound: SimctlListBound(),
            slimmer: .live
        )
    }

    /// Test seam: a scripted `simctl` and private capacity/provenance stores.
    /// Without `startBootStatus`, bootstatus goes through `execute` too.
    init(
        execute: @escaping @Sendable (String) async throws -> String,
        capacity: SimulatorCapacity = .live,
        provenance: SimulatorProvenance = .live,
        runnerHome: String = RunnerManager.baseDir,
        startBootStatus: (@Sendable (String) throws -> BootStatusChild)? = nil,
        bootWait: SimulatorBootWait = SimulatorBootWait(pollInterval: 0.01, environment: [:]),
        startList: (@Sendable ([String]) throws -> SimctlListChild)? = nil,
        listBound: SimctlListBound = SimctlListBound(pollInterval: 0.01, environment: [:]),
        slimmer: SimulatorSlimmer = .disabled
    ) {
        self.execute = execute
        self.startList = startList
        self.listBound = listBound
        self.slimmer = slimmer
        self.capacity = capacity
        self.provenance = provenance
        self.runnerHome = runnerHome
        self.startBootStatus = startBootStatus ?? { ExecutorBootStatusChild(udid: $0, execute: execute) }
        self.bootWait = bootWait
    }

    public init(from decoder: Decoder) throws {
        self.init()
    }

    /// `xcrun simctl list <arguments>`, bounded by `listBound` (a stalled call
    /// is ended by its pid and run once more, then fails).
    func simctlList(_ arguments: [String]) async throws -> String {
        let command = (["xcrun", "simctl", "list"] + arguments).joined(separator: " ")
        guard let startList else { return try await execute(command) }
        return try await listBound.run(command: command, start: { try startList(["list"] + arguments) })
    }

    public func listDevices() async throws -> [SimulatorDevice] {
        let output = try await simctlList(["devices", "--json"])
        guard let data = output.data(using: .utf8) else { return [] }
        let parsed = try JSONDecoder().decode(SimctlDeviceList.self, from: data)
        return parsed.allDevices
    }

    public func bootedDevice() async throws -> SimulatorDevice {
        let devices = try await listDevices()
        guard let booted = devices.first(where: { $0.isBooted }) else {
            throw GrantivaError.simulatorNotRunning
        }
        return booted
    }

    /// The only booted simulator. With several booted this is an error naming
    /// them, never a guess: the first booted device may be one the user is
    /// using, and capture would drive it.
    public func soleBootedDevice() async throws -> SimulatorDevice {
        try Self.soleBooted(in: try await listDevices())
    }

    static func soleBooted(in devices: [SimulatorDevice]) throws -> SimulatorDevice {
        let booted = devices.filter(\.isBooted)
        guard let first = booted.first else { throw GrantivaError.simulatorNotRunning }
        guard booted.count == 1 else {
            let names = booted.map { "\($0.name) (\($0.udid))" }.joined(separator: ", ")
            throw GrantivaError.invalidArgument(
                "\(booted.count) simulators are booted: \(names). Pass --simulator <name|UDID> or set simulator: in grantiva.yml."
            )
        }
        return first
    }

    public func bootedUDID() async throws -> String {
        try await bootedDevice().udid
    }

    /// The line emitted while a boot waits for host capacity, and the level it
    /// must go out at.
    ///
    /// `.warning`, not `.info`: this is the only explanation for a stall that
    /// runs to `GRANTIVA_SIMULATOR_WAIT_TIMEOUT_SECONDS` — ten minutes by
    /// default — before failing. `--quiet` drops everything below `.warning`,
    /// and a silenced wait is indistinguishable from a hang. A host already at
    /// its simulator limit is an abnormal condition: the caller has to free a
    /// device or raise the cap, and can do neither without being told.
    static func capacityWait(
        sessions: [ManagedSimulatorSession],
        maximum: Int
    ) -> (level: Logger.Level, message: String) {
        let owners = sessions.map { "\($0.name) [\($0.sessionId)]" }.joined(separator: ", ")
        return (.warning, "Waiting for simulator capacity (\(sessions.count)/\(maximum)): \(owners)")
    }

    /// The line for any wait in `reserve`. Waiting on a twin that is booting
    /// the same device is not a capacity wait, and says so.
    static func waitMessage(_ wait: SimulatorCapacity.Wait, maximum: Int) -> (level: Logger.Level, message: String) {
        switch wait {
        case .capacity(let sessions):
            return capacityWait(sessions: sessions, maximum: maximum)
        case .deviceBusy(let holder):
            return (.notice, "Waiting for \(holder.name) (\(holder.udid)): another Grantiva process (pid \(holder.ownerPID)) is booting it.")
        }
    }

    /// Boots a simulator and takes a capacity slot for it.
    ///
    /// Only simulators Grantiva boots count toward the limit. A device that is
    /// already booted with no Grantiva record was booted by someone else (Xcode,
    /// `simctl boot`): it is used as-is, takes no slot, and is therefore never
    /// listed by `simulator sessions` or shut down by `simulator teardown`.
    ///
    /// `ephemeral` marks a slot taken for a single run: without a
    /// `GRANTIVA_SESSION_ID` it is released once this process exits. `ensure`
    /// takes a durable slot that lasts until the device is shut down.
    public func boot(nameOrUDID: String, ephemeral: Bool = false) async throws -> SimulatorDevice {
        let device = try await exactDevice(nameOrUDID: nameOrUDID)
        if device.isBooted {
            let snapshot = try await capacity.snapshot(devices: { try await listDevices() })
            guard try capacity.sessions(snapshot: snapshot).contains(where: { $0.udid == device.udid }) else {
                return device
            }
        }
        _ = try await capacity.reserve(device: device, ephemeral: ephemeral, devices: { try await listDevices() }) { wait, elapsed in
            guard Int(elapsed) % 10 == 0 else { return }
            let line = Self.waitMessage(wait, maximum: capacity.maximum)
            GrantivaLog.logger.log(level: line.level, "\(line.message)")
        }
        // Set once `simctl boot` has succeeded: from then on the device is
        // this record's to shut down, whatever happens to this process.
        var bootIssued = false
        do {
            // Look again: the wait may have been for another process that
            // was booting this very device (two `ensure`s of one name), and
            // booting a Booted device fails (CoreSimulator code 405).
            let current = try await exactDevice(nameOrUDID: device.udid)
            if !current.isBooted {
                // Recorded before the boot is issued (IOS-015): an ensure
                // that hangs, fails or is interrupted from here on still
                // leaves a record `teardown --session-id` shuts the device
                // down by (`SimulatorCapacity.prune` keeps it).
                try capacity.markBootIssued(udid: device.udid)
                _ = try await execute("xcrun simctl boot \(device.udid)")
                bootIssued = true
                _ = try await waitForBoot(udid: device.udid)
                await slimmer.slimIfNeeded(udid: device.udid, provenance: provenance)
            }
            // The boot this record belongs to: a later boot by anyone else
            // (`simctl shutdown` then `boot`) makes the record stale.
            let bootedAt = try await exactDevice(nameOrUDID: device.udid).lastUsedAt
            try capacity.activate(udid: device.udid, bootedByGrantiva: !current.isBooted, bootedAt: bootedAt)
        } catch {
            // A device this call booted keeps its record; anything else
            // gives the reservation back.
            if !bootIssued { try? capacity.releaseReservation(udid: device.udid) }
            throw error
        }
        return try await exactDevice(nameOrUDID: device.udid)
    }

    /// Waits for a booted device to finish booting, bounded by `bootWait`:
    /// `simctl bootstatus -b`, or `simctl list` showing it Booted once
    /// bootstatus has had its grace period (IOS-015).
    func waitForBoot(udid: String) async throws -> SimulatorBootWait.Outcome {
        try await bootWait.wait(
            udid: udid,
            start: { try startBootStatus(udid) },
            isBooted: { try await exactDevice(nameOrUDID: udid).isBooted }
        )
    }

    /// Boots the default simulator `name`, which nothing named: only one
    /// Grantiva created (it is in the created-simulator ledger). A simulator
    /// of that name the user created is refused, booted or not, before any
    /// slot is reserved or `simctl boot` runs; the refusal names it and how to
    /// pick a simulator (`override`, see `DefaultSimulator.notCreatedRefusal`).
    public func bootDefault(name: String, ephemeral: Bool = false, override: String = "--simulator") async throws -> SimulatorDevice {
        let device = try await checkDefault(name: name, override: override)
        return try await boot(nameOrUDID: device.udid, ephemeral: ephemeral)
    }

    /// `bootDefault`'s check alone, so a command can refuse before it says
    /// or prepares anything: the simulator named `name`, if Grantiva created it.
    @discardableResult
    public func checkDefault(name: String, override: String = "--simulator") async throws -> SimulatorDevice {
        let device = try await exactDevice(nameOrUDID: name)
        guard try provenance.contains(udid: device.udid) else {
            throw GrantivaError.invalidArgument(
                DefaultSimulator.notCreatedRefusal(name: device.name, udid: device.udid, override: override)
            )
        }
        return device
    }

    /// The only booted simulator, as the `--no-build` capture's default
    /// (nothing named one, no runner session), only if Grantiva created it:
    /// the same rule as the default name (L08).
    public func soleBootedDefault(override: String = "--simulator") async throws -> SimulatorDevice {
        let device = try await soleBootedDevice()
        guard try provenance.contains(udid: device.udid) else {
            throw GrantivaError.invalidArgument(DefaultSimulator.notCreatedRefusal(
                name: device.name, udid: device.udid, override: override, soleBooted: true
            ))
        }
        return device
    }

    /// The UDIDs in the created-simulator ledger; empty when it cannot be read.
    public func createdUDIDs() -> Set<String> {
        Set(((try? provenance.all()) ?? []).map(\.udid))
    }

    /// Resolves only the requested name or UDID. It never substitutes an arbitrary booted device.
    public func exactDevice(nameOrUDID: String) async throws -> SimulatorDevice {
        let matches = try await listDevices().filter { $0.name == nameOrUDID || $0.udid == nameOrUDID }
        guard matches.count == 1, let device = matches.first else {
            let message = matches.isEmpty
                ? "Simulator not found: \"\(nameOrUDID)\"" + (DefaultSimulator.notFoundHint(for: nameOrUDID).map { ".\($0)" } ?? "")
                : "Multiple simulators are named \"\(nameOrUDID)\"; use a UDID"
            throw GrantivaError.invalidArgument(message)
        }
        return device
    }

    /// Creates or reuses a simulator named `name`.
    ///
    /// An existing device with that name is looked up first and reused, so
    /// `--name` alone is enough to reuse any simulator, whatever it is called.
    /// `deviceType` and `runtime` are checked against it only when given.
    /// Creating a new device needs a device type: `deviceType`, or a device
    /// model inferred from the name (so `--name "iPhone 17"` is enough); the
    /// runtime defaults to the newest installed one. The result reports the
    /// device's own type and runtime.
    public func ensure(
        name: String,
        deviceType: String? = nil,
        runtime requestedRuntime: String? = nil,
        boot shouldBoot: Bool
    ) async throws -> SimulatorProvisionResult {
        let catalog = try await simulatorCatalog()
        let requestedType: SimctlCatalog.DeviceType? = try deviceType.map { deviceType in
            guard let match = catalog.deviceTypes.first(where: {
                $0.name.caseInsensitiveCompare(deviceType) == .orderedSame || $0.identifier == deviceType
            }) else {
                throw GrantivaError.invalidArgument("Simulator device type not found: \"\(deviceType)\"")
            }
            return match
        }
        let availableRuntimes = catalog.runtimes.filter { $0.isAvailable && $0.identifier.contains("iOS") }
        /// The installed runtimes that `wanted` can mean. Two runtimes can have
        /// the same version: Xcode installs a separate iOS 27.2 runtime that
        /// supports only iPhone Duo. The device type selects between them.
        func runtimeCandidates(_ wanted: String) throws -> [SimctlCatalog.Runtime] {
            if wanted.lowercased() == "latest" {
                guard !availableRuntimes.isEmpty else {
                    throw GrantivaError.invalidArgument("No available iOS simulator runtime is installed")
                }
                return availableRuntimes
            }
            let matches = availableRuntimes.filter { $0.identifier == wanted || $0.name == wanted || $0.version == wanted }
            guard !matches.isEmpty else {
                throw GrantivaError.invalidArgument("Simulator runtime not found or unavailable: \"\(wanted)\"")
            }
            return matches
        }
        func newestRuntime(in candidates: [SimctlCatalog.Runtime], supporting type: String?) -> SimctlCatalog.Runtime? {
            candidates.filter { $0.supports(type) }.max { versionIsLess($0.version, $1.version) }
        }
        let pinnedRuntimes = try requestedRuntime.map(runtimeCandidates)

        // The look-up/create pair runs under a cross-process lock so two
        // concurrent runs asking for the same name reuse one device instead of
        // both observing "not found" and creating duplicates.
        let (created, provisionedUDID): (Bool, String) = try await provenance.withProvisioningLock {
            let named = try await listDevices().filter { $0.name == name }
            if named.count > 1 { throw GrantivaError.invalidArgument("Multiple simulators are named \"\(name)\"; delete duplicates or use a unique name") }
            if let existing = named.first {
                // Only enforce the configuration the caller actually asked for.
                let typeMatches = requestedType.map { existing.deviceTypeIdentifier == $0.identifier } ?? true
                let wantedRuntime = pinnedRuntimes.flatMap { newestRuntime(in: $0, supporting: existing.deviceTypeIdentifier) }
                let runtimeMatches = pinnedRuntimes.map { candidates in
                    candidates.contains { $0.shortName == existing.runtime && $0.version == wantedRuntime?.version }
                } ?? true
                guard typeMatches && runtimeMatches else {
                    let requested = [requestedType?.name, (wantedRuntime ?? pinnedRuntimes?.first)?.name].compactMap { $0 }.joined(separator: ", ")
                    // Names, as the result reports them; the identifier only
                    // when the catalog has no name for it.
                    let typeName = catalog.deviceTypes.first { $0.identifier == existing.deviceTypeIdentifier }?.name
                        ?? existing.deviceTypeIdentifier ?? "unknown"
                    let runtimeName = catalog.runtimes.first { $0.shortName == existing.runtime }?.name ?? existing.runtimeName
                    throw GrantivaError.invalidArgument("Simulator \"\(name)\" exists with incompatible configuration (device type: \(typeName), runtime: \(runtimeName)); requested \(requested)")
                }
                return (false, existing.udid)
            }
            let type: SimctlCatalog.DeviceType
            if let requestedType {
                type = requestedType
            } else {
                guard let inferred = Self.inferDeviceType(fromName: name, in: catalog.deviceTypes.map { ($0.name, $0.identifier) }) else {
                    throw GrantivaError.invalidArgument(
                        "Could not infer a device type from the name \"\(name)\". "
                            + "Include a device model in the name (for example \"iPhone 17\") or pass --device-type."
                    )
                }
                guard let match = catalog.deviceTypes.first(where: { $0.identifier == inferred.identifier }) else {
                    throw GrantivaError.invalidArgument("Simulator device type not found: \"\(inferred.name)\"")
                }
                type = match
            }
            let candidates = try pinnedRuntimes ?? runtimeCandidates("latest")
            guard let runtime = newestRuntime(in: candidates, supporting: type.identifier) else {
                let names = Set(candidates.map(\.name)).sorted().joined(separator: ", ")
                throw GrantivaError.invalidArgument("\(type.name) is not supported by the simulator runtime: \(names)")
            }
            let udid = try await execute("xcrun simctl create \(shellQuoted(name)) \(shellQuoted(type.identifier)) \(shellQuoted(runtime.identifier))")
            try provenance.register(udid: udid, name: name)
            return (true, udid)
        }
        let udid = provisionedUDID
        if shouldBoot {
            do {
                _ = try await boot(nameOrUDID: udid)
            } catch {
                // A failed ensure (most often a capacity-wait timeout) leaves
                // the host as it found it: remove a device this call created.
                // A reused device is never touched.
                if created {
                    try? await removeCreatedDevice(udid: udid)
                }
                throw error
            }
        }
        let device = try await exactDevice(nameOrUDID: udid)
        let geometry = shouldBoot ? try await displayGeometry(udid: udid) : nil
        // Report what the device actually is, not what was requested or inferred.
        let typeName = catalog.deviceTypes.first { $0.identifier == device.deviceTypeIdentifier }?.name
            ?? device.deviceTypeIdentifier ?? "unknown"
        let runtimeName = catalog.runtimes.first { $0.shortName == device.runtime }?.name ?? device.runtime
        return SimulatorProvisionResult(name: name, udid: udid, deviceType: typeName, runtime: runtimeName, created: created, state: device.state, pointWidth: geometry?.points[0], pointHeight: geometry?.points[1], pixelWidth: geometry?.pixels[0], pixelHeight: geometry?.pixels[1], displayScale: geometry?.scale)
    }

    /// Undoes `ensure`'s creation of `udid`. Runs under the provisioning lock
    /// so no concurrent `ensure` can look the name up mid-removal, and backs
    /// off entirely if another process already holds a capacity record for
    /// the device (it reused it in the meantime).
    private func removeCreatedDevice(udid: String) async throws {
        try await provenance.withProvisioningLock {
            let me = getpid()
            // Atomically confirm no other process holds the device and park a
            // pending record under this pid, so a concurrent `ensure` that
            // reused it waits in `reserve` instead of booting into the delete.
            guard try capacity.claimForRemoval(udid: udid, name: udid) else { return }
            if (try? await exactDevice(nameOrUDID: udid))?.isBooted == true {
                _ = try? await execute("xcrun simctl shutdown \(shellQuoted(udid))")
            }
            _ = try? await execute("xcrun simctl delete \(shellQuoted(udid))")
            try? capacity.remove(udid: udid, ownedBy: me)
            try? provenance.remove(udid: udid)
            removeDeviceHomes(udid)
            removeLockFile(udid)
        }
    }

    public func delete(name: String) async throws -> SimulatorDevice {
        let device = try await exactDevice(nameOrUDID: name)
        _ = try await execute("xcrun simctl delete \(shellQuoted(device.udid))")
        try capacity.remove(udid: device.udid)
        try provenance.remove(udid: device.udid)
        removeDeviceHomes(device.udid)
        removeLockFile(device.udid)
        return device
    }

    /// Where this manager's runner home keeps simulator leases.
    private var leaseDirectory: String { "\(runnerHome)/locks" }

    /// Removes the lease file of a device that is gone, unless a run holds
    /// it: taking the lease and releasing it unlinks the file.
    private func removeLockFile(_ udid: String) {
        (try? SimulatorLease.acquire(udid: udid, directory: leaseDirectory))?.release()
    }

    /// Removes `udid`'s runner homes for `delete` and `cleanup`, whose output
    /// has no place for them, logging any that could not be removed.
    private func removeDeviceHomes(_ udid: String) {
        for failure in WDADeviceHome.removeAll(runnerBase: runnerHome, deviceID: udid).failures {
            GrantivaLog.logger.warning("\(Self.homeRemovalWarning(failure))")
        }
    }

    static func homeRemovalWarning(_ failure: String) -> String {
        "Could not remove the runner home \(WDADeviceHome.withoutTrailingPeriod(failure)). Delete it by hand."
    }

    public func managedSessions() async throws -> [ManagedSimulatorSession] {
        try capacity.sessions(snapshot: await capacity.snapshot(devices: { try await listDevices() }))
    }

    /// Ends a session. Simulators Grantiva created are deleted outright;
    /// pre-existing devices the session merely booted are only shut down.
    public func teardown(sessionId: String) async throws -> [SimulatorTeardownOutcome] {
        let snapshot = try await capacity.snapshot(devices: { try await listDevices() })
        return try await end(try capacity.sessions(snapshot: snapshot).filter { $0.sessionId == sessionId }, devices: snapshot.devices)
    }

    /// Ends whatever session owns `udid`. Used by
    /// `teardown --udid` when the caller knows the device but not the ticket.
    ///
    /// A device with no record (booted outside Grantiva, then run on) still
    /// has runner homes; they are removed while no run holds the device, and
    /// reported in an outcome with no session.
    public func teardown(udid: String) async throws -> [SimulatorTeardownOutcome] {
        let snapshot = try await capacity.snapshot(devices: { try await listDevices() })
        let devices = snapshot.devices
        let records = try capacity.sessions(snapshot: snapshot).filter { $0.udid == udid }
        guard records.isEmpty else { return try await end(records, devices: devices) }
        // Holding the lease keeps a run from starting in the device's home
        // while it is removed. A device a run holds is not idle: say who
        // holds it rather than leave the caller guessing.
        let lease: SimulatorLease
        do {
            lease = try SimulatorLease.acquire(udid: udid, directory: leaseDirectory)
        } catch where SimulatorLease.isOwnershipRefusal(error) {
            throw GrantivaError.unavailable(SimulatorLease.inUseMessage(
                udid: udid, holder: SimulatorLease.claim(udid: udid, directory: leaseDirectory)
            ))
        }
        defer { lease.release() }
        let homes = WDADeviceHome.removeAll(runnerBase: runnerHome, deviceID: udid)
        guard !homes.removed.isEmpty || !homes.failures.isEmpty else { return [] }
        return [SimulatorTeardownOutcome(
            udid: udid, session: nil, deleted: false,
            deviceHomesRemoved: homes.removed, deviceHomeFailures: homes.failures
        )]
    }

    /// Releases each record. A booted device is shut down, and then deleted
    /// if Grantiva created it, only when Grantiva itself booted it
    /// (`bootedByGrantiva == true`). A device someone else booted, including
    /// one recorded by 2.0.1 (no flag), is left running and only released.
    private func end(_ records: [ManagedSimulatorSession], devices: [SimulatorDevice]) async throws -> [SimulatorTeardownOutcome] {
        var outcomes: [SimulatorTeardownOutcome] = []
        for record in records {
            let booted = devices.first(where: { $0.udid == record.udid })?.isBooted == true
            let ours = record.bootedByGrantiva == true
            if booted && ours {
                _ = try await execute("xcrun simctl shutdown \(shellQuoted(record.udid))")
            }
            let created = try provenance.contains(udid: record.udid) && (!booted || ours)
            if created {
                _ = try await execute("xcrun simctl delete \(shellQuoted(record.udid))")
                try provenance.remove(udid: record.udid)
                removeLockFile(record.udid)
            }
            try capacity.remove(udid: record.udid)
            let homes = WDADeviceHome.removeAll(runnerBase: runnerHome, deviceID: record.udid)
            outcomes.append(SimulatorTeardownOutcome(
                session: record, deleted: created,
                deviceHomesRemoved: homes.removed, deviceHomeFailures: homes.failures
            ))
        }
        return outcomes
    }

    /// Deletes every Grantiva-created simulator that is shut down and no
    /// longer part of an active managed session. Ledger entries for devices
    /// that no longer exist are pruned. Never touches user-created devices.
    public func cleanup() async throws -> [CreatedSimulatorRecord] {
        let snapshot = try await capacity.snapshot(devices: { try await listDevices() })
        let devices = snapshot.devices
        let active = Set(try capacity.sessions(snapshot: snapshot).map(\.udid))
        var removed: [CreatedSimulatorRecord] = []
        for record in try provenance.all() {
            guard let device = devices.first(where: { $0.udid == record.udid }) else {
                try provenance.remove(udid: record.udid)
                continue
            }
            guard !device.isBooted, !active.contains(record.udid) else { continue }
            _ = try await execute("xcrun simctl delete \(shellQuoted(record.udid))")
            try provenance.remove(udid: record.udid)
            removeDeviceHomes(record.udid)
            removeLockFile(record.udid)
            removed.append(record)
        }
        return removed
    }

    /// Picks the device type a simulator name refers to: the longest catalog
    /// device-type name contained in `name`, matched case-insensitively. The
    /// longest match wins so "BLE iPhone 17 Pro" resolves to "iPhone 17 Pro"
    /// rather than "iPhone 17".
    static func inferDeviceType(
        fromName name: String,
        in deviceTypes: [(name: String, identifier: String)]
    ) -> (name: String, identifier: String)? {
        let haystack = name.lowercased()
        return deviceTypes
            .filter { haystack.contains($0.name.lowercased()) }
            .max { $0.name.count < $1.name.count }
    }

    /// The newest iPhone device type an installed iOS runtime can run, for
    /// suggestions such as doctor's fix line and `init`'s default; nil when
    /// simctl is unavailable or no iOS runtime is installed.
    public func newestIPhone() async -> String? {
        guard let output = try? await simctlList(["devicetypes", "runtimes", "--json"]) else { return nil }
        return Self.newestIPhone(catalogJSON: Data(output.utf8))
    }

    /// The iPhone type with the highest minimum runtime that the newest
    /// available iOS runtime satisfies. An installed runtime must support the type. Ties go to simctl's order, which lists
    /// the newest models first.
    static func newestIPhone(catalogJSON: Data) -> String? {
        guard let catalog = try? JSONDecoder().decode(SimctlCatalog.self, from: catalogJSON) else { return nil }
        let runtimes = catalog.runtimes
            .filter { $0.isAvailable && ($0.platform == "iOS" || $0.identifier.contains(".iOS-")) }
        let installed = runtimes.map(\.version).max(by: versionIsLess)
        guard let installed else { return nil }
        var best: (name: String, min: String)?
        for type in catalog.devicetypes where type.productFamily == "iPhone" || type.name.hasPrefix("iPhone") {
            let min = type.minRuntimeVersionString ?? "0"
            guard !versionIsLess(installed, min), runtimes.contains(where: { $0.supports(type.identifier) }) else { continue }
            if best == nil || versionIsLess(best!.min, min) { best = (type.name, min) }
        }
        return best?.name
    }

    private func simulatorCatalog() async throws -> SimctlCatalog {
        let data = try await simctlList(["devicetypes", "runtimes", "--json"]).data(using: .utf8) ?? Data()
        return try JSONDecoder().decode(SimctlCatalog.self, from: data)
    }

    public func displayGeometry(udid: String) async throws -> SimulatorDisplayGeometry {
        func value(_ key: String) async throws -> Double {
            guard let number = Double(try await execute("xcrun simctl getenv \(shellQuoted(udid)) \(key)")) else { throw GrantivaError.invalidArgument("Could not read simulator display metric \(key)") }
            return number
        }
        let pixelWidth = try await value("SIMULATOR_MAINSCREEN_WIDTH")
        let pixelHeight = try await value("SIMULATOR_MAINSCREEN_HEIGHT")
        let scale = try await value("SIMULATOR_MAINSCREEN_SCALE")
        return Self.geometry(pixelWidth: pixelWidth, pixelHeight: pixelHeight, scale: scale)
    }

    static func geometry(pixelWidth: Double, pixelHeight: Double, scale: Double) -> SimulatorDisplayGeometry {
        SimulatorDisplayGeometry(
            points: [Int((pixelWidth / scale).rounded()), Int((pixelHeight / scale).rounded())],
            pixels: [Int(pixelWidth.rounded()), Int(pixelHeight.rounded())],
            scale: scale
        )
    }
}

private func versionIsLess(_ lhs: String, _ rhs: String) -> Bool {
    let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
    let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
    for index in 0..<max(left.count, right.count) {
        let l = index < left.count ? left[index] : 0
        let r = index < right.count ? right[index] : 0
        if l != r { return l < r }
    }
    return false
}

private struct SimctlCatalog: Decodable {
    struct DeviceType: Decodable {
        let name: String; let identifier: String
        var minRuntimeVersionString: String? = nil
        var productFamily: String? = nil
    }
    struct Runtime: Decodable {
        let name: String; let identifier: String; let version: String; let isAvailable: Bool
        var platform: String? = nil
        var supportedDeviceTypes: [SupportedDeviceType]? = nil
        struct SupportedDeviceType: Decodable { let identifier: String }
        /// Returns `true` if this runtime can run `deviceType`. If the type is
        /// unknown, or simctl reports no list, there is nothing to exclude.
        func supports(_ deviceType: String?) -> Bool {
            guard let deviceType, let supportedDeviceTypes else { return true }
            return supportedDeviceTypes.contains { $0.identifier == deviceType }
        }
        var shortName: String { identifier.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "") }
    }
    let devicetypes: [DeviceType]
    let runtimes: [Runtime]
    var deviceTypes: [DeviceType] { devicetypes }
}

// MARK: - simctl JSON Parsing

struct SimctlDeviceList: Decodable {
    let devices: [String: [SimctlDevice]]

    struct SimctlDevice: Decodable {
        let name: String
        let udid: String
        let state: String
        let isAvailable: Bool
        let deviceTypeIdentifier: String?
        let lastUsedAt: String?
    }

    var allDevices: [SimulatorDevice] {
        devices.flatMap { (runtime, devs) in
            devs.map { dev in
                SimulatorDevice(
                    name: dev.name,
                    udid: dev.udid,
                    state: dev.state,
                    runtime: runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: ""),
                    isAvailable: dev.isAvailable,
                    deviceTypeIdentifier: dev.deviceTypeIdentifier,
                    lastUsedAt: dev.lastUsedAt
                )
            }
        }
        // A total order: simctl's JSON is a dictionary keyed by runtime, so
        // devices sharing a name would otherwise come back in a different
        // order from one process to the next.
        .sorted { ($0.name, $0.runtime, $0.udid) < ($1.name, $1.runtime, $1.udid) }
    }
}
