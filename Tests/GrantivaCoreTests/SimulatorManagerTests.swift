import XCTest
@testable import GrantivaCore

final class SimulatorManagerTests: XCTestCase {
    // MARK: - I02: never guess among several booted simulators

    private func device(_ name: String, _ udid: String, _ state: String = "Booted") -> SimulatorDevice {
        SimulatorDevice(name: name, udid: udid, state: state, runtime: "iOS-26-0", isAvailable: true)
    }

    func testSoleBootedReturnsTheOnlyBootedSimulator() throws {
        let devices = [device("Off", "OFF", "Shutdown"), device("qa-ios-1", "QA-1")]
        XCTAssertEqual(try SimulatorManager.soleBooted(in: devices).udid, "QA-1")
    }

    func testSoleBootedRefusesToPickAmongSeveralAndNamesThem() {
        let devices = [device("iPhone 17 Pro", "B27D7D31"), device("qa-ios-1", "QA-1")]
        XCTAssertThrowsError(try SimulatorManager.soleBooted(in: devices)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("iPhone 17 Pro (B27D7D31)"), message)
            XCTAssertTrue(message.contains("qa-ios-1 (QA-1)"), message)
            XCTAssertTrue(message.contains("--simulator"), message)
            XCTAssertTrue(message.contains("simulator:"), message)
        }
    }

    func testSoleBootedWithNoneBootedIsSimulatorNotRunning() {
        XCTAssertThrowsError(try SimulatorManager.soleBooted(in: [device("Off", "OFF", "Shutdown")])) { error in
            guard case GrantivaError.simulatorNotRunning = error else { return XCTFail("\(error)") }
        }
    }

    func testIPhone15ProPixelMetricsConvertToExpectedPointGeometry() {
        let geometry = SimulatorManager.geometry(pixelWidth: 1179, pixelHeight: 2556, scale: 3)
        XCTAssertEqual(geometry.points, [393, 852])
        XCTAssertEqual(geometry.pixels, [1179, 2556])
        XCTAssertEqual(geometry.scale, 3)
    }

    func testCaptureTargetEncodesNamedSimulatorAndExactGeometry() throws {
        let target = CaptureSimulatorTarget(
            name: "APP-302 iPhone 393x852",
            udid: "12988233-030E-4824-A490-218913870F59",
            geometry: .init(points: [393, 852], pixels: [1179, 2556], scale: 3)
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(target)) as? [String: Any])
        XCTAssertEqual(object["name"] as? String, "APP-302 iPhone 393x852")
        XCTAssertEqual((object["point_dimensions"] as? [String: Int])?["width"], 393)
        XCTAssertEqual((object["point_dimensions"] as? [String: Int])?["height"], 852)
        XCTAssertEqual((object["pixel_dimensions"] as? [String: Int])?["width"], 1179)
        XCTAssertEqual((object["pixel_dimensions"] as? [String: Int])?["height"], 2556)
    }

    // MARK: - Device type inference

    private let catalog: [(name: String, identifier: String)] = [
        ("iPhone 16", "com.apple.CoreSimulator.SimDeviceType.iPhone-16"),
        ("iPhone 17", "com.apple.CoreSimulator.SimDeviceType.iPhone-17"),
        ("iPhone 17 Pro", "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"),
        ("iPad Pro 11-inch (M4)", "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M4"),
    ]

    func testInfersTheDeviceTypeFromASimulatorName() {
        // `grantiva simulator ensure --name "iPhone 17"` must work on its own.
        let inferred = SimulatorManager.inferDeviceType(fromName: "iPhone 17", in: catalog)
        XCTAssertEqual(inferred?.identifier, "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
    }

    func testTheLongestMatchingDeviceTypeWins() {
        let inferred = SimulatorManager.inferDeviceType(fromName: "BLE iPhone 17 Pro", in: catalog)
        XCTAssertEqual(inferred?.name, "iPhone 17 Pro")
    }

    func testInferenceIsCaseInsensitive() {
        XCTAssertEqual(
            SimulatorManager.inferDeviceType(fromName: "app-925 iphone 16", in: catalog)?.name,
            "iPhone 16"
        )
    }

    func testInferenceFailsWhenTheNameNamesNoDevice() {
        XCTAssertNil(SimulatorManager.inferDeviceType(fromName: "APP-652 device", in: catalog))
    }

    // MARK: - newest installed iPhone (doctor and init suggest it instead of "iPhone 16")

    func testNewestIPhoneSkipsTypesNewerThanTheInstalledRuntimes() throws {
        let json = #"""
        {"devicetypes":[
          {"name":"iPhone 18 Pro","identifier":"t.18p","minRuntimeVersionString":"27.0.0","productFamily":"iPhone"},
          {"name":"iPad Pro","identifier":"t.ipad","minRuntimeVersionString":"26.0.0","productFamily":"iPad"},
          {"name":"iPhone 17 Pro","identifier":"t.17p","minRuntimeVersionString":"26.0.0","productFamily":"iPhone"},
          {"name":"iPhone 17e","identifier":"t.17e","minRuntimeVersionString":"26.3.0","productFamily":"iPhone"},
          {"name":"iPhone 16","identifier":"t.16","minRuntimeVersionString":"18.0.0","productFamily":"iPhone"}
        ],"runtimes":[
          {"name":"iOS 26.2","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-2","version":"26.2","isAvailable":true,"platform":"iOS"},
          {"name":"iOS 27.0","identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-0","version":"27.0","isAvailable":false,"platform":"iOS"}
        ]}
        """#
        XCTAssertEqual(SimulatorManager.newestIPhone(catalogJSON: Data(json.utf8)), "iPhone 17 Pro")
    }

    func testNewestIPhoneIsNilWithoutAnIOSRuntime() {
        let json = #"{"devicetypes":[{"name":"iPhone 17","identifier":"t","minRuntimeVersionString":"26.0.0","productFamily":"iPhone"}],"runtimes":[]}"#
        XCTAssertNil(SimulatorManager.newestIPhone(catalogJSON: Data(json.utf8)))
        XCTAssertNil(SimulatorManager.newestIPhone(catalogJSON: Data("not json".utf8)))
    }

    // MARK: - Two runtimes with one version

    /// iOS 27.2 for most models, and a second iOS 27.2 for iPhone Duo only, in either order.
    private static func duoCatalog(duoFirst: Bool, withDuoRuntime: Bool = true) -> String {
        let prefix = "com.apple.CoreSimulator.SimRuntime."
        let main = #"{"name":"iOS 27.2","identifier":"\#(prefix)iOS-27-2","version":"27.2","isAvailable":true,"platform":"iOS","supportedDeviceTypes":[{"identifier":"t.17"}]}"#
        let duo = #"{"name":"iOS 27.2","identifier":"\#(prefix)iOS-27-2-iPhone19-4","version":"27.2","isAvailable":true,"platform":"iOS","supportedDeviceTypes":[{"identifier":"t.duo"}]}"#
        let runtimes = withDuoRuntime ? (duoFirst ? [duo, main] : [main, duo]) : [main]
        return #"""
        {"devicetypes":[
          {"name":"iPhone Duo","identifier":"t.duo","minRuntimeVersionString":"27.1.0","productFamily":"iPhone"},
          {"name":"iPhone 17","identifier":"t.17","minRuntimeVersionString":"26.0.0","productFamily":"iPhone"}
        ],"runtimes":[\#(runtimes.joined(separator: ","))]}
        """#
    }

    func testEnsureSelectsTheRuntimeThatSupportsTheDeviceType() async throws {
        for duoFirst in [true, false] {
            for runtime in [nil, "latest", "27.2", "iOS 27.2"] {
                let simctl = FakeSimctl(devices: [])
                simctl.catalog = Self.duoCatalog(duoFirst: duoFirst)
                let (manager, _, _) = makeManager(simctl)
                let phone = try await manager.ensure(name: "iPhone 17", runtime: runtime, boot: false)
                let duo = try await manager.ensure(name: "iPhone Duo", runtime: runtime, boot: false)
                XCTAssertTrue(phone.created && duo.created)
                let creates = simctl.commands.filter { $0.hasPrefix("xcrun simctl create ") }
                XCTAssertTrue(creates[0].hasSuffix("iOS-27-2'"), creates[0])
                XCTAssertTrue(creates[1].hasSuffix("iOS-27-2-iPhone19-4'"), creates[1])
                // The same request again uses the same simulators.
                let again = try await manager.ensure(name: "iPhone 17", runtime: runtime, boot: false)
                let duoAgain = try await manager.ensure(name: "iPhone Duo", runtime: runtime, boot: false)
                XCTAssertFalse(again.created || duoAgain.created)
            }
        }
    }

    func testEnsureNamesTheRuntimeThatDoesNotSupportTheDeviceType() async throws {
        let simctl = FakeSimctl(devices: [])
        simctl.catalog = Self.duoCatalog(duoFirst: false, withDuoRuntime: false)
        let (manager, _, _) = makeManager(simctl)
        do {
            _ = try await manager.ensure(name: "iPhone Duo", boot: false)
            XCTFail("ensure must fail")
        } catch {
            XCTAssertTrue("\(error)".contains("iPhone Duo is not supported"), "\(error)")
        }
        XCTAssertFalse(simctl.commands.contains { $0.hasPrefix("xcrun simctl create ") })
    }

    func testNewestIPhoneNeedsARuntimeThatSupportsIt() {
        let without = Self.duoCatalog(duoFirst: false, withDuoRuntime: false)
        XCTAssertEqual(SimulatorManager.newestIPhone(catalogJSON: Data(without.utf8)), "iPhone 17")
        let with = Self.duoCatalog(duoFirst: false)
        XCTAssertEqual(SimulatorManager.newestIPhone(catalogJSON: Data(with.utf8)), "iPhone Duo")
    }

    // MARK: - Fake simctl harness

    private func makeManager(
        _ simctl: FakeSimctl,
        maximum: Int = 4,
        waitTimeout: TimeInterval = 0
    ) -> (SimulatorManager, SimulatorCapacity, SimulatorProvenance) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grantiva-manager-tests-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: directory) }
        let capacity = SimulatorCapacity(directory: directory, maximum: maximum, waitTimeout: waitTimeout, pollInterval: 0.01)
        let provenance = SimulatorProvenance(directory: directory)
        // Runner homes live under the temp dir, never the real ~/.grantiva.
        let manager = SimulatorManager(
            execute: simctl.execute, capacity: capacity, provenance: provenance,
            runnerHome: "\(directory)/runner"
        )
        return (manager, capacity, provenance)
    }

    private func makeDeviceHome(_ capacity: SimulatorCapacity, _ udid: String) throws -> String {
        let home = WDADeviceHome.path(runnerHome: "\(capacity.directory)/runner", deviceID: udid)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        return home
    }

    // MARK: - Device homes live under every runner version

    private func makeVersionedDeviceHome(_ capacity: SimulatorCapacity, stamp: String, _ udid: String) throws -> String {
        let home = "\(capacity.directory)/runner/versions/\(stamp)/devices/\(udid)"
        try FileManager.default.createDirectory(atPath: "\(home)/cache", withIntermediateDirectories: true)
        return home
    }

    func testTeardownRemovesTheDeviceHomeUnderEveryRunnerVersion() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Mine", udid: "MINE-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        _ = try await manager.boot(nameOrUDID: "MINE-1")
        let current = try makeVersionedDeviceHome(capacity, stamp: "1.1.28-grantiva.8+android-drivers-2", "MINE-1")
        let older = try makeVersionedDeviceHome(capacity, stamp: "1.1.18-grantiva.7+android-drivers-2", "MINE-1")
        let legacy = try makeDeviceHome(capacity, "MINE-1")
        let other = try makeVersionedDeviceHome(capacity, stamp: "1.1.28-grantiva.8+android-drivers-2", "OTHER-1")

        let outcomes = try await manager.teardown(udid: "MINE-1")

        let fm = FileManager.default
        XCTAssertFalse(fm.fileExists(atPath: current))
        XCTAssertFalse(fm.fileExists(atPath: older))
        XCTAssertFalse(fm.fileExists(atPath: legacy))
        XCTAssertTrue(fm.fileExists(atPath: other), "another simulator's home is left alone")
        XCTAssertEqual(Set(outcomes.flatMap(\.deviceHomesRemoved)), [current, older, legacy])
        XCTAssertEqual(outcomes.flatMap(\.deviceHomeFailures), [])
    }

    func testTeardownReportsADeviceHomeItCannotRemove() async throws {
        try XCTSkipIf(geteuid() == 0, "a read-only parent does not stop root from removing the home")
        let simctl = FakeSimctl(devices: [
            .init(name: "Mine", udid: "MINE-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        _ = try await manager.boot(nameOrUDID: "MINE-1")
        let stuck = try makeVersionedDeviceHome(capacity, stamp: "v1", "MINE-1")
        let devices = (stuck as NSString).deletingLastPathComponent
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: devices)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: devices) }

        let outcomes = try await manager.teardown(udid: "MINE-1")

        XCTAssertEqual(outcomes.map(\.udid), ["MINE-1"], "the session is still released")
        let failures = outcomes.flatMap(\.deviceHomeFailures)
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.contains(stuck) == true, "\(failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stuck))
    }

    func testFailedEnsureAndCleanupRemoveTheDevicesRunnerHome() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, provenance) = makeManager(simctl, maximum: 1)
        try await fillCapacity(capacity, with: simctl)
        let created = try makeDeviceHome(capacity, "CREATED-1")
        do {
            _ = try await manager.ensure(name: "qa-ios-2", deviceType: "iPhone 17", runtime: "26.0", boot: true)
            XCTFail("expected a capacity timeout")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: created))

        simctl.add(.init(name: "Old", udid: "OLD-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17))
        try provenance.register(udid: "OLD-1", name: "Old")
        let old = try makeDeviceHome(capacity, "OLD-1")
        let removed = try await manager.cleanup()
        XCTAssertEqual(removed.map(\.udid), ["OLD-1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
    }

    // MARK: - I08: pre-booted devices are not Grantiva's

    func testBootingAnAlreadyBootedDeviceTakesNoSlotAndTeardownNeverShutsItDown() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Manual", udid: "MANUAL-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)

        _ = try await manager.boot(nameOrUDID: "MANUAL-1")

        let devices = try await manager.listDevices()
        let snapshot = try await capacity.snapshot(devices: { devices })
        XCTAssertEqual(try capacity.sessions(snapshot: snapshot), [])
        let byUDID = try await manager.teardown(udid: "MANUAL-1")
        let bySession = try await manager.teardown(sessionId: "simulator:MANUAL-1")
        XCTAssertEqual(byUDID, [])
        XCTAssertEqual(bySession, [])
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl shutdown") }, "\(simctl.commands)")
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl boot ") })
        XCTAssertEqual(simctl.device("MANUAL-1")?.state, "Booted")
    }

    func testBootingAShutdownDeviceTakesASlotAndTeardownShutsItDown() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Mine", udid: "MINE-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)

        _ = try await manager.boot(nameOrUDID: "MINE-1")
        let devices = try await manager.listDevices()
        let snapshot = try await capacity.snapshot(devices: { devices })
        XCTAssertEqual(try capacity.sessions(snapshot: snapshot).map(\.udid), ["MINE-1"])

        let outcomes = try await manager.teardown(udid: "MINE-1")
        XCTAssertEqual(outcomes.map(\.udid), ["MINE-1"])
        XCTAssertTrue(simctl.commands.contains("xcrun simctl shutdown 'MINE-1'"))
    }

    private func seed(_ records: [ManagedSimulatorSession], into capacity: SimulatorCapacity) throws {
        try FileManager.default.createDirectory(atPath: capacity.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(records).write(to: URL(fileURLWithPath: "\(capacity.directory)/sessions.json"))
    }

    // A record 2.0.1 wrote for a hand-booted device has no bootedByGrantiva
    // flag. Teardown releases it but must not shut the device down, nor
    // delete it even when Grantiva created it.
    func testTeardownNeverShutsDownADeviceFromALegacyRecord() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Legacy", udid: "LEGACY-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, provenance) = makeManager(simctl)
        try provenance.register(udid: "LEGACY-1", name: "Legacy")
        try seed([ManagedSimulatorSession(
            udid: "LEGACY-1", name: "Legacy", sessionId: "qa-ios-manual",
            ownerPID: 4242, acquiredAt: Date(), state: .active
        )], into: capacity)

        let outcomes = try await manager.teardown(sessionId: "qa-ios-manual")

        XCTAssertEqual(outcomes.map(\.udid), ["LEGACY-1"])
        XCTAssertEqual(outcomes.map(\.deleted), [false])
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl shutdown") || $0.contains("simctl delete") }, "\(simctl.commands)")
        XCTAssertEqual(simctl.device("LEGACY-1")?.state, "Booted")
        let devices = try await manager.listDevices()
        let snapshot = try await capacity.snapshot(devices: { devices })
        XCTAssertEqual(try capacity.sessions(snapshot: snapshot), [])
    }

    // A Grantiva-created simulator shut down and booted again with plain
    // `simctl` is no longer the boot Grantiva recorded: its old record is
    // stale. Teardown must neither shut it down nor delete it, and it holds
    // no slot.
    func testTeardownLeavesASimulatorRebootedOutsideGrantivaAlone() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, provenance) = makeManager(simctl)
        let ensured = try await manager.ensure(name: "side iPhone 17", runtime: "26.0", boot: true)
        let session = capacity.sessionId ?? "simulator:\(ensured.udid)"

        simctl.rebootOutsideGrantiva(ensured.udid)
        let before = simctl.commands.count

        let sessions = try await manager.managedSessions()
        XCTAssertEqual(sessions, [])
        let outcomes = try await manager.teardown(sessionId: session)

        XCTAssertEqual(outcomes, [])
        let after = simctl.commands.dropFirst(before)
        XCTAssertFalse(after.contains { $0.contains("simctl shutdown") || $0.contains("simctl delete") }, "\(after)")
        XCTAssertEqual(simctl.device(ensured.udid)?.state, "Booted")
        XCTAssertTrue(try provenance.contains(udid: ensured.udid))
    }

    // The boot Grantiva recorded is still the device's boot: teardown ends it.
    func testTeardownStillEndsTheBootGrantivaRecorded() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, _) = makeManager(simctl)
        let ensured = try await manager.ensure(name: "side iPhone 17", runtime: "26.0", boot: true)
        let session = capacity.sessionId ?? "simulator:\(ensured.udid)"

        let outcomes = try await manager.teardown(sessionId: session)

        XCTAssertEqual(outcomes.map(\.deleted), [true])
        XCTAssertNil(simctl.device(ensured.udid))
    }

    func testEnsureTakesADurableSlotAndARunTakesAnEphemeralOne() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "A", udid: "A-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
            .init(name: "B", udid: "B-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)

        _ = try await manager.ensure(name: "A", boot: true)
        _ = try await manager.boot(nameOrUDID: "B-1", ephemeral: true)

        let a = try capacity.records(udid: "A-1").first
        let b = try capacity.records(udid: "B-1").first
        XCTAssertEqual(a?.ephemeral, false)
        XCTAssertEqual(a?.bootedByGrantiva, true)
        XCTAssertEqual(b?.ephemeral, true)
        XCTAssertEqual(b?.bootedByGrantiva, true)
    }

    // The simctl-call refactor must not change a single command string.
    func testBootAndGeometryIssueTheSameSimctlCommandsAsBefore() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "qa-x", udid: "QAX-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, _, _) = makeManager(simctl)

        _ = try await manager.ensure(name: "qa-x", boot: true)

        let issued = simctl.commands.filter { !$0.hasPrefix("xcrun simctl list") }
        XCTAssertEqual(issued, [
            "xcrun simctl boot QAX-1",
            "xcrun simctl bootstatus QAX-1 -b",
            "xcrun simctl getenv 'QAX-1' SIMULATOR_MAINSCREEN_WIDTH",
            "xcrun simctl getenv 'QAX-1' SIMULATOR_MAINSCREEN_HEIGHT",
            "xcrun simctl getenv 'QAX-1' SIMULATOR_MAINSCREEN_SCALE",
        ])
    }

    // MARK: - I10: ensure reuses by name before inferring

    func testBareEnsureReusesAModelLessNameWithItsOwnTypeAndRuntime() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "qa-x", udid: "QAX-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, _, _) = makeManager(simctl)

        let result = try await manager.ensure(name: "qa-x", boot: false)

        XCTAssertEqual(result.udid, "QAX-1")
        XCTAssertFalse(result.created)
        XCTAssertEqual(result.deviceType, "iPhone 17")
        XCTAssertEqual(result.runtime, "iOS 26.0")
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl create") })
    }

    func testBareEnsureReportsTheExistingRuntimeNotTheNewest() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "QA iPhone 17 Pro", udid: "PIN-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17Pro),
        ])
        let (manager, _, _) = makeManager(simctl)

        let result = try await manager.ensure(name: "QA iPhone 17 Pro", boot: false)
        XCTAssertEqual(result.runtime, "iOS 26.0")
        XCTAssertEqual(result.deviceType, "iPhone 17 Pro")
    }

    func testEnsureWithOnlyADeviceTypeDoesNotRejectAnOlderRuntime() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "QA iPhone 17 Pro", udid: "PIN-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17Pro),
        ])
        let (manager, _, _) = makeManager(simctl)

        let result = try await manager.ensure(name: "QA iPhone 17 Pro", deviceType: "iPhone 17 Pro", boot: false)
        XCTAssertEqual(result.udid, "PIN-1")
        XCTAssertEqual(result.runtime, "iOS 26.0")
    }

    func testEnsureStillRejectsAnExplicitlyMismatchedRuntime() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "qa-x", udid: "QAX-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, _, _) = makeManager(simctl)

        do {
            _ = try await manager.ensure(name: "qa-x", runtime: "27.0", boot: false)
            XCTFail("expected an incompatible-configuration error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("incompatible configuration"), "\(error)")
        }
    }

    func testBareEnsureOfAnUnknownModelLessNameStillFailsToInfer() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, _, _) = makeManager(simctl)

        do {
            _ = try await manager.ensure(name: "qa-new", boot: false)
            XCTFail("expected the inference error")
        } catch {
            let message = (error as? GrantivaError)?.errorDescription ?? String(describing: error)
            XCTAssertTrue(message.contains("Could not infer a device type from the name \"qa-new\""), message)
        }
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl create") })
    }

    // MARK: - I14: a timed-out ensure leaves no device behind

    private func fillCapacity(_ capacity: SimulatorCapacity, with simctl: FakeSimctl) async throws {
        let other = SimulatorDevice(name: "Other", udid: "OTHER-1", state: "Booted", runtime: "iOS-26-0", isAvailable: true)
        simctl.add(.init(name: "Other", udid: "OTHER-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17))
        _ = try await capacity.reserve(device: other, devices: { [other] })
        try capacity.activate(udid: other.udid)
    }

    func testEnsureDeletesTheDeviceItCreatedWhenTheCapacityWaitTimesOut() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, provenance) = makeManager(simctl, maximum: 1)
        try await fillCapacity(capacity, with: simctl)

        do {
            _ = try await manager.ensure(name: "qa-ios-2", deviceType: "iPhone 17", runtime: "26.0", boot: true)
            XCTFail("expected a capacity timeout")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Timed out"), "\(error)")
        }

        let created = try XCTUnwrap(simctl.createdUDIDs.first)
        XCTAssertTrue(simctl.commands.contains("xcrun simctl delete '\(created)'"), "\(simctl.commands)")
        XCTAssertNil(simctl.device(created))
        XCTAssertFalse(try provenance.contains(udid: created))
    }

    // Another process holds a record for the device ensure just created (it
    // reused it under its own lock turn): the failed ensure must back off.
    func testFailedEnsureLeavesACreatedDeviceAloneWhenAnotherProcessHoldsIt() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, provenance) = makeManager(simctl)
        let foreign = ManagedSimulatorSession(
            udid: "CREATED-1", name: "qa-ios-2", sessionId: "someone-else",
            ownerPID: 1, acquiredAt: Date(), state: .pending
        )
        try seed([foreign], into: capacity)

        do {
            _ = try await manager.ensure(name: "qa-ios-2", deviceType: "iPhone 17", runtime: "26.0", boot: true)
            XCTFail("expected the boot to fail")
        } catch {}

        XCTAssertEqual(simctl.createdUDIDs, ["CREATED-1"])
        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl shutdown") || $0.contains("simctl delete") }, "\(simctl.commands)")
        XCTAssertEqual(try capacity.records(udid: "CREATED-1"), [foreign])
        XCTAssertTrue(try provenance.contains(udid: "CREATED-1"))
    }

    // While the created device is being deleted, a pending record owned by
    // this process holds it, so a concurrent ensure's reserve waits instead
    // of booting it. The record is gone afterwards.
    func testFailedEnsureHoldsAPendingRecordWhileDeletingTheDevice() async throws {
        let simctl = FakeSimctl(devices: [])
        let (manager, capacity, _) = makeManager(simctl, maximum: 1)
        try await fillCapacity(capacity, with: simctl)
        let seen = Recorded()
        simctl.onDelete = { _ in seen.value = try? capacity.records(udid: "CREATED-1") }

        do {
            _ = try await manager.ensure(name: "qa-ios-2", deviceType: "iPhone 17", runtime: "26.0", boot: true)
            XCTFail("expected a capacity timeout")
        } catch {}

        let during = try XCTUnwrap(seen.value)
        XCTAssertEqual(during.map(\.state), [.pending])
        XCTAssertEqual(during.map(\.ownerPID), [getpid()])
        XCTAssertEqual(try capacity.records(udid: "CREATED-1"), [])
    }

    func testEnsureNeverDeletesAReusedDeviceWhenTheCapacityWaitTimesOut() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "qa-ios-2", udid: "REUSED-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl, maximum: 1)
        try await fillCapacity(capacity, with: simctl)

        do {
            _ = try await manager.ensure(name: "qa-ios-2", deviceType: "iPhone 17", runtime: "26.0", boot: true)
            XCTFail("expected a capacity timeout")
        } catch {}

        XCTAssertFalse(simctl.commands.contains { $0.contains("simctl delete") }, "\(simctl.commands)")
        XCTAssertNotNil(simctl.device("REUSED-1"))
    }
}

extension SimulatorManagerTests {
    private func tempRoot() -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("grantiva-manager-tests-\(UUID().uuidString)").path
        addTeardownBlock { try? FileManager.default.removeItem(atPath: directory) }
        return directory
    }

    // MARK: - K67: a twin's boot is waited on, not repeated

    func testBootWaitingOnATwinsBootIssuesNoSecondBoot() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Race", udid: "RACE-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let directory = tempRoot()
        let capacity = SimulatorCapacity(directory: directory, maximum: 4, waitTimeout: 10, pollInterval: 0.02)
        let manager = SimulatorManager(
            execute: { command in
                let result = try await simctl.execute(command)
                if command == "xcrun simctl list devices --json",
                   simctl.commands.filter({ $0 == command }).count == 2 {
                    // Capture Shutdown, then activate the twin before returning that snapshot.
                    _ = try await simctl.execute("xcrun simctl boot RACE-1")
                    try capacity.activate(udid: "RACE-1", bootedByGrantiva: true)
                }
                return result
            }, capacity: capacity, provenance: SimulatorProvenance(directory: directory),
            runnerHome: "\(directory)/runner"
        )
        // The twin (another live Grantiva process: pid 1 always exists)
        // reserved the device and is booting it.
        let twin = ManagedSimulatorSession(
            udid: "RACE-1", name: "Race", sessionId: capacity.sessionId ?? "simulator:RACE-1",
            ownerPID: 1, acquiredAt: Date(), state: .pending, ephemeral: false
        )
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode([twin]).write(to: URL(fileURLWithPath: "\(directory)/sessions.json"))

        let provenance = SimulatorProvenance(directory: directory)
        try provenance.register(udid: "RACE-1", name: "Race")
        let device = try await manager.boot(nameOrUDID: "RACE-1")

        XCTAssertEqual(device.state, "Booted")
        let boots = simctl.commands.filter { $0.hasPrefix("xcrun simctl boot ") }
        XCTAssertEqual(boots.count, 1, "only the twin booted the device: \(simctl.commands)")
        let record = try XCTUnwrap(try capacity.records(udid: "RACE-1").first)
        XCTAssertEqual(record.state, .active)
        XCTAssertEqual(record.bootedByGrantiva, true)
        XCTAssertEqual(record.ownerPID, twin.ownerPID)
        XCTAssertEqual(record.acquiredAt, twin.acquiredAt)
        let outcomes = try await manager.teardown(udid: "RACE-1")
        XCTAssertEqual(outcomes.first?.deleted, true)
        XCTAssertNil(simctl.device("RACE-1"))
        XCTAssertTrue(simctl.commands.contains { $0.hasPrefix("xcrun simctl shutdown ") })
    }

    func testATwinWaitIsNotReportedAsACapacityWait() {
        let twin = ManagedSimulatorSession(
            udid: "RACE-1", name: "Race iPhone 17", sessionId: "qa", ownerPID: 4242, acquiredAt: Date(), state: .pending
        )
        let wait = SimulatorManager.waitMessage(.deviceBusy(twin), maximum: 6)
        XCTAssertFalse(wait.message.contains("capacity"), wait.message)
        XCTAssertTrue(wait.message.contains("Race iPhone 17 (RACE-1)"), wait.message)
        XCTAssertTrue(wait.message.contains("another Grantiva process (pid 4242) is booting it"), wait.message)

        let full = SimulatorManager.waitMessage(.capacity([twin]), maximum: 6)
        XCTAssertEqual(full.message, SimulatorManager.capacityWait(sessions: [twin], maximum: 6).message)
    }

    // MARK: - K69: teardown --udid without a record still removes the home

    func testTeardownWithoutARecordRemovesTheDeviceHomeAndReportsIt() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Manual", udid: "MANUAL-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        let home = try makeVersionedDeviceHome(capacity, stamp: "v1", "MANUAL-1")
        let other = try makeVersionedDeviceHome(capacity, stamp: "v1", "OTHER-1")

        let outcomes = try await manager.teardown(udid: "MANUAL-1")

        XCTAssertFalse(FileManager.default.fileExists(atPath: home))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other))
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.udid, "MANUAL-1")
        XCTAssertNil(outcomes.first?.session)
        XCTAssertEqual(outcomes.first?.deviceHomesRemoved, [home])
        XCTAssertFalse(simctl.commands.contains { $0.contains("shutdown") || $0.contains("delete") }, "\(simctl.commands)")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(outcomes)) as? [[String: Any]])
        XCTAssertEqual(object.first?["deviceHomesRemoved"] as? [String], [home])
        XCTAssertEqual(object.first?["udid"] as? String, "MANUAL-1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: SimulatorLease.leasePath(udid: "MANUAL-1", directory: "\(capacity.directory)/runner/locks")))
    }

    func testTeardownWithoutARecordSaysWhoIsUsingABusyDevice() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Manual", udid: "MANUAL-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        let home = try makeVersionedDeviceHome(capacity, stamp: "v1", "MANUAL-1")
        let run = try SimulatorLease.acquire(udid: "MANUAL-1", directory: "\(capacity.directory)/runner/locks")
        defer { run.release() }
        run.recordRunner(pid: 4242, keepAlive: true)

        do {
            _ = try await manager.teardown(udid: "MANUAL-1")
            XCTFail("a busy device is not torn down silently")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            XCTAssertTrue(message.contains("MANUAL-1 is in use by a Grantiva run"), message)
            XCTAssertTrue(message.contains("grantiva pid \(getpid())"), message)
            XCTAssertTrue(message.contains("grantiva-runner pid 4242"), message)
            XCTAssertFalse(message.contains("--force"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home), "a run is using it")
    }

    // A lease failure that is not "someone holds it" (here the locks
    // directory cannot be created) is an error, not an empty result.
    func testTeardownWithoutARecordReportsALeaseItCannotTake() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Manual", udid: "MANUAL-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        let home = try makeVersionedDeviceHome(capacity, stamp: "v1", "MANUAL-1")
        // A file where the locks directory should be.
        try Data().write(to: URL(fileURLWithPath: "\(capacity.directory)/runner/locks"))

        do {
            let outcomes = try await manager.teardown(udid: "MANUAL-1")
            XCTFail("expected the lease failure to propagate, got \(outcomes)")
        } catch {
            XCTAssertFalse(SimulatorLease.isOwnershipRefusal(error), "\(error)")
            XCTAssertFalse("\(error)".contains("is in use"), "\(error)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: home), "nothing removed without the lease")
    }

    func testInUseMessageForARunnerStartSessionNamesRunnerStop() {
        let claim = SimulatorLeaseClaim(
            pid: 77, udid: "S-1", startedAt: Date(), runnerPID: 77, keepAlive: true,
            handedOff: true, projectDirectory: "/tmp/p"
        )
        let message = SimulatorLease.inUseMessage(udid: "S-1", holder: claim)
        XCTAssertTrue(message.contains("`grantiva runner start` session (grantiva-runner pid 77)"), message)
        XCTAssertTrue(message.contains("`grantiva runner stop` (from /tmp/p)"), message)
        XCTAssertFalse(message.contains("--force"), message)
    }

    func testTeardownWithoutARecordOrHomeReportsNothing() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Manual", udid: "MANUAL-1", state: "Booted", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, _, _) = makeManager(simctl)
        let outcomes = try await manager.teardown(udid: "MANUAL-1")
        XCTAssertEqual(outcomes, [])
    }

    // MARK: - K107-a: deleting a device removes its lock file

    func testDeleteRemovesTheDevicesLockFile() async throws {
        let simctl = FakeSimctl(devices: [
            .init(name: "Gone", udid: "GONE-1", state: "Shutdown", runtime: "iOS-26-0", type: FakeSimctl.iPhone17),
        ])
        let (manager, capacity, _) = makeManager(simctl)
        let locks = "\(capacity.directory)/runner/locks"
        try FileManager.default.createDirectory(atPath: locks, withIntermediateDirectories: true)
        let path = SimulatorLease.leasePath(udid: "GONE-1", directory: locks)
        FileManager.default.createFile(atPath: path, contents: Data())

        _ = try await manager.delete(name: "Gone")

        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}

/// A stateful stand-in for the handful of `simctl` commands SimulatorManager issues.
final class FakeSimctl: @unchecked Sendable {
    static let iPhone17 = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
    static let iPhone17Pro = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"

    struct Device {
        var name: String
        var udid: String
        var state: String
        var runtime: String
        var type: String
        /// simctl's `lastUsedAt`: the moment of the device's current boot.
        var lastUsedAt: String? = nil
    }

    private let lock = NSLock()
    private var boots = 0
    private var devices: [Device]
    private var recorded: [String] = []
    private var created: [String] = []
    /// Called (outside the lock) with each `simctl delete` command before it runs.
    var onDelete: (@Sendable (String) -> Void)?

    /// The state `simctl boot` leaves a device in.
    var bootState = "Booted"

    init(devices: [Device]) { self.devices = devices }

    var commands: [String] { lock.withLock { recorded } }
    var createdUDIDs: [String] { lock.withLock { created } }
    func device(_ udid: String) -> Device? { lock.withLock { devices.first { $0.udid == udid } } }
    func add(_ device: Device) { lock.withLock { devices.append(device) } }
    /// `xcrun simctl shutdown` then `boot` run by hand, outside Grantiva.
    func rebootOutsideGrantiva(_ udid: String) { lock.withLock { setState(udid, "Booted") } }

    func execute(_ command: String) async throws -> String {
        if command.hasPrefix("xcrun simctl delete "), let onDelete { onDelete(command) }
        return try lock.withLock {
            recorded.append(command)
            let words = command.split(separator: " ").map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            switch true {
            case command == "xcrun simctl list devices --json":
                return deviceListJSON()
            case command == "xcrun simctl list devicetypes runtimes --json":
                return catalog
            case command.hasPrefix("xcrun simctl create "):
                let parts = command.components(separatedBy: "'")
                let udid = "CREATED-\(created.count + 1)"
                let runtime = parts[5].replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")
                devices.append(Device(name: parts[1], udid: udid, state: "Shutdown", runtime: runtime, type: parts[3]))
                created.append(udid)
                return udid
            case command.hasPrefix("xcrun simctl boot "):
                setState(words[3], bootState)
                return ""
            case command.hasPrefix("xcrun simctl shutdown "):
                setState(words[3], "Shutdown")
                return ""
            case command.hasPrefix("xcrun simctl delete "):
                devices.removeAll { $0.udid == words[3] }
                return ""
            case command.hasPrefix("xcrun simctl bootstatus "):
                return ""
            case command.hasPrefix("xcrun simctl getenv "):
                return command.hasSuffix("SCALE") ? "3" : "1000"
            default:
                throw GrantivaError.commandFailed("unexpected command: \(command)", 1)
            }
        }
    }

    private func setState(_ udid: String, _ state: String) {
        guard let index = devices.firstIndex(where: { $0.udid == udid }) else { return }
        devices[index].state = state
        if state == "Booted" {
            boots += 1
            devices[index].lastUsedAt = "2026-10-15T00:00:\(String(format: "%02d", boots))Z"
        }
    }

    private func deviceListJSON() -> String {
        var byRuntime: [String: [[String: Any]]] = [:]
        for device in devices {
            var entry: [String: Any] = [
                "name": device.name, "udid": device.udid, "state": device.state,
                "isAvailable": true, "deviceTypeIdentifier": device.type,
            ]
            if let lastUsedAt = device.lastUsedAt { entry["lastUsedAt"] = lastUsedAt }
            byRuntime["com.apple.CoreSimulator.SimRuntime.\(device.runtime)", default: []].append(entry)
        }
        let data = try! JSONSerialization.data(withJSONObject: ["devices": byRuntime])
        return String(decoding: data, as: UTF8.self)
    }

    var catalog = FakeSimctl.catalogJSON
    static let catalogJSON = """
    {"devicetypes": [
      {"name": "iPhone 17", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"},
      {"name": "iPhone 17 Pro", "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"}
    ], "runtimes": [
      {"name": "iOS 26.0", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-26-0", "version": "26.0", "isAvailable": true},
      {"name": "iOS 27.0", "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-0", "version": "27.0", "isAvailable": true}
    ]}
    """
}

private final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ManagedSimulatorSession]?
    var value: [ManagedSimulatorSession]? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
