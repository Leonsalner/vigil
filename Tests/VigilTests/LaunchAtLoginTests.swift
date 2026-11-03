import Foundation
import ServiceManagement
import Testing
@testable import Vigil

/// Stands in for SMAppService.mainApp; never touches the real login items.
@MainActor
private final class FakeLoginItemService: LoginItemService {
    struct Failure: LocalizedError {
        var errorDescription: String? { "Operation not permitted" }
    }

    var status: SMAppService.Status = .notRegistered
    var statusAfterRegister: SMAppService.Status = .enabled
    var fails = false
    var calls: [String] = []

    func register() throws {
        calls.append("register")
        if fails { throw Failure() }
        status = statusAfterRegister
    }

    func unregister() throws {
        calls.append("unregister")
        if fails { throw Failure() }
        status = .notRegistered
    }
}

@MainActor
struct LaunchAtLoginTests {
    @Test func defaultsOff() {
        let login = LaunchAtLogin(service: FakeLoginItemService())
        #expect(!login.isOn)
        #expect(login.message == nil)
        #expect(!login.needsApproval)
    }

    @Test func turningOnRegisters() {
        let fake = FakeLoginItemService()
        let login = LaunchAtLogin(service: fake)
        login.set(true)
        #expect(fake.calls == ["register"])
        #expect(login.isOn)
        #expect(login.message == nil)
    }

    @Test func turningOffUnregisters() {
        let fake = FakeLoginItemService()
        fake.status = .enabled
        let login = LaunchAtLogin(service: fake)
        #expect(login.isOn)
        login.set(false)
        #expect(fake.calls == ["unregister"])
        #expect(!login.isOn)
    }

    @Test func failureRevertsAndShowsOneLine() {
        let fake = FakeLoginItemService()
        fake.fails = true
        let login = LaunchAtLogin(service: fake)
        login.set(true)
        #expect(!login.isOn)
        #expect(login.message == "Operation not permitted")
        fake.fails = false
        login.set(true)
        #expect(login.isOn)
        #expect(login.message == nil)
    }

    @Test func requiresApprovalShowsHint() {
        let fake = FakeLoginItemService()
        fake.statusAfterRegister = .requiresApproval
        let login = LaunchAtLogin(service: fake)
        login.set(true)
        #expect(login.isOn)
        #expect(login.needsApproval)
        #expect(LaunchAtLogin.approvalHint == "Allow Vigil in System Settings › General › Login Items")
    }

    @Test func followsStatusChangedInSystemSettings() {
        let fake = FakeLoginItemService()
        let login = LaunchAtLogin(service: fake)
        fake.status = .enabled
        login.refresh()
        #expect(login.isOn)
        #expect(fake.calls.isEmpty)
    }

    /// Under `swift test` the default service is the inert one, never SMAppService.
    @Test func inertOutsidePackagedApp() {
        #expect(LaunchAtLogin.defaultService(packaged: false) is UnavailableLoginItemService)
        #expect(LaunchAtLogin.defaultService() is UnavailableLoginItemService)
        let login = LaunchAtLogin()
        #expect(!login.isOn)
        login.set(true)
        #expect(!login.isOn)
        #expect(login.message == "Needs Vigil.app")
    }
}
