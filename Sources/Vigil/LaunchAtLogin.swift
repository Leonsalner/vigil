import AppKit
import Foundation
import ServiceManagement
import SwiftUI

/// The part of `SMAppService` Vigil uses; tests inject a fake.
@MainActor
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Outside the packaged app (and so under `swift test`) nothing reaches SMAppService.
@MainActor
struct UnavailableLoginItemService: LoginItemService {
    struct NeedsApp: LocalizedError {
        var errorDescription: String? { "Needs Vigil.app" }
    }

    var status: SMAppService.Status { .notRegistered }
    func register() throws { throw NeedsApp() }
    func unregister() throws { throw NeedsApp() }
}

/// B57: "Open Vigil at login", off by default. The switch shows macOS's own status, so changes
/// made in System Settings › Login Items show up the next time it is read.
@MainActor
final class LaunchAtLogin: ObservableObject {
    static let approvalHint = "Allow Vigil in System Settings › General › Login Items"

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var message: String?
    private let service: LoginItemService

    init(service: LoginItemService = LaunchAtLogin.defaultService()) {
        self.service = service
        refresh()
    }

    static func defaultService(packaged: Bool = NotificationClients.isPackagedApp(
        bundleID: Bundle.main.bundleIdentifier, path: Bundle.main.bundlePath)) -> LoginItemService {
        packaged ? SMAppService.mainApp : UnavailableLoginItemService()
    }

    var isOn: Bool { status == .enabled || status == .requiresApproval }
    var needsApproval: Bool { status == .requiresApproval }

    func refresh() { status = service.status }

    /// A failure leaves the switch as macOS reports it and shows one line.
    func set(_ on: Bool) {
        message = nil
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            message = error.localizedDescription
        }
        refresh()
    }
}

/// The switch and its one optional line, shared by Settings › General and the setup Done page.
struct LaunchAtLoginRow: View {
    @StateObject private var login = LaunchAtLogin()

    var body: some View {
        Toggle("Open Vigil at login", isOn: Binding(get: { login.isOn }, set: { login.set($0) }))
            .onAppear { login.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                login.refresh()
            }
        if let message = login.message {
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else if login.needsApproval {
            Text(LaunchAtLogin.approvalHint).font(.callout).foregroundStyle(.secondary)
        }
    }
}
