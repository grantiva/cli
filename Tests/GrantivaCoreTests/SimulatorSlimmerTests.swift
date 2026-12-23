import XCTest
@testable import GrantivaCore

final class SimulatorSlimmerTests: XCTestCase {
    func testModeDefaultsToCreated() {
        XCTAssertEqual(SimulatorSlimmer.parseMode(nil), .created)
        XCTAssertEqual(SimulatorSlimmer.parseMode(""), .created)
    }

    func testModeParsesKnownValues() {
        XCTAssertEqual(SimulatorSlimmer.parseMode("always"), .always)
        XCTAssertEqual(SimulatorSlimmer.parseMode(" ALWAYS "), .always)
        XCTAssertEqual(SimulatorSlimmer.parseMode("off"), .off)
        XCTAssertEqual(SimulatorSlimmer.parseMode("0"), .off)
    }

    func testUnknownModeFallsBackToCreated() {
        XCTAssertEqual(SimulatorSlimmer.parseMode("alwayz"), .created)
    }

    func testPolicy() {
        XCTAssertTrue(SimulatorSlimmer.shouldSlim(mode: .created, createdByGrantiva: true))
        XCTAssertFalse(SimulatorSlimmer.shouldSlim(mode: .created, createdByGrantiva: false))
        XCTAssertTrue(SimulatorSlimmer.shouldSlim(mode: .always, createdByGrantiva: false))
        XCTAssertFalse(SimulatorSlimmer.shouldSlim(mode: .off, createdByGrantiva: true))
    }

    func testArgumentsWithoutExcept() {
        XCTAssertEqual(SimulatorSlimmer.arguments(udid: "U1", except: nil), ["on", "U1", "--no-reboot"])
        XCTAssertEqual(SimulatorSlimmer.arguments(udid: "U1", except: " , "), ["on", "U1", "--no-reboot"])
    }

    func testArgumentsWithExcept() {
        XCTAssertEqual(
            SimulatorSlimmer.arguments(udid: "U1", except: "store, web"),
            ["on", "U1", "--no-reboot", "--except", "store,web"]
        )
    }

    func testExecutablePathFindsToolOnPATH() throws {
        let directory = NSTemporaryDirectory() + "grantiva-slimmer-tests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let tool = "\(directory)/simslim"
        FileManager.default.createFile(atPath: tool, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])

        let slimmer = SimulatorSlimmer(environment: ["PATH": directory], executableCandidates: [])
        XCTAssertEqual(slimmer.executablePath(), tool)
    }

    func testExecutablePathIsNilWhenMissing() {
        let slimmer = SimulatorSlimmer(environment: ["PATH": "/nonexistent"], executableCandidates: [])
        XCTAssertNil(slimmer.executablePath())
    }

    func testSlimIfNeededSkipsWhenOff() async {
        let slimmer = SimulatorSlimmer(environment: [SimulatorSlimmer.modeVariable: "off"], executableCandidates: [])
        let slimmed = await slimmer.slimIfNeeded(udid: "U1")
        XCTAssertFalse(slimmed)
    }

    /// Writes a fake `simslim` with `body` and a ledger that contains the simulator `U1`.
    private func fixture(_ body: String) throws -> (directory: String, tool: String, provenance: SimulatorProvenance) {
        let directory = NSTemporaryDirectory() + "grantiva-slimmer-tests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: directory) }
        let tool = "\(directory)/simslim"
        FileManager.default.createFile(atPath: tool, contents: Data("#!/bin/sh\n\(body)\n".utf8), attributes: [.posixPermissions: 0o755])
        let provenance = SimulatorProvenance(directory: "\(directory)/ledger")
        try provenance.register(udid: "U1", name: "iPhone")
        return (directory, tool, provenance)
    }

    func testSlimIfNeededRunsTheToolOnlyForCreatedSimulators() async throws {
        let (directory, tool, provenance) = try fixture("echo \"$@\" >> \"$(dirname \"$0\")/calls\"")
        let slimmer = SimulatorSlimmer(
            environment: [SimulatorSlimmer.exceptVariable: "store"], executableCandidates: [tool], pollInterval: 0.01
        )
        let created = await slimmer.slimIfNeeded(udid: "U1", provenance: provenance)
        let other = await slimmer.slimIfNeeded(udid: "U2", provenance: provenance)
        XCTAssertTrue(created)
        XCTAssertFalse(other)
        XCTAssertEqual(try String(contentsOfFile: "\(directory)/calls", encoding: .utf8), "on U1 --no-reboot --except store\n")
    }

    func testAFailedToolDoesNotThrow() async throws {
        let (_, tool, provenance) = try fixture("exit 1")
        let slimmer = SimulatorSlimmer(environment: [:], executableCandidates: [tool], pollInterval: 0.01)
        let slimmed = await slimmer.slimIfNeeded(udid: "U1", provenance: provenance)
        XCTAssertFalse(slimmed)
    }

    func testAToolThatDoesNotReturnIsStopped() async throws {
        let (_, tool, provenance) = try fixture("exec sleep 60")
        let slimmer = SimulatorSlimmer(environment: [:], executableCandidates: [tool], timeout: 0.3, pollInterval: 0.01)
        let start = Date()
        let slimmed = await slimmer.slimIfNeeded(udid: "U1", provenance: provenance)
        XCTAssertFalse(slimmed)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }
}

final class SimulatorSlimmerDoctorTests: XCTestCase {
    func testDoctorWarnsWhenSimslimIsMissing() {
        let slimmer = SimulatorSlimmer(environment: ["PATH": "/nonexistent"], executableCandidates: [])
        let check = DoctorRunner().checkSimslim(slimmer: slimmer)
        XCTAssertEqual(check.status, .warning)
        XCTAssertEqual(check.section, .advisory)
        XCTAssertEqual(check.fix, "Run: brew install mobai-app/tap/simslim")
    }

    func testDoctorIsOkWhenSlimmingIsOff() {
        let slimmer = SimulatorSlimmer(environment: [SimulatorSlimmer.modeVariable: "off"], executableCandidates: [])
        XCTAssertEqual(DoctorRunner().checkSimslim(slimmer: slimmer).status, .ok)
    }

    func testIsActiveNeedsToolAndMode() {
        let missing = SimulatorSlimmer(environment: ["PATH": "/nonexistent"], executableCandidates: [])
        XCTAssertFalse(missing.isActive)
        let off = SimulatorSlimmer(environment: [SimulatorSlimmer.modeVariable: "off"], executableCandidates: ["/bin/sh"])
        XCTAssertFalse(off.isActive)
        let present = SimulatorSlimmer(environment: [:], executableCandidates: ["/bin/sh"])
        XCTAssertTrue(present.isActive)
    }
}
