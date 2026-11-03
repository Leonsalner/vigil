import Combine
import Foundation
import VigilCLICore

/// Memory-only CLI confirmations. The store remains the sole owner of the B45 operation.
@MainActor
final class CLIResetController: ObservableObject {
    struct Prompt {
        let id: String
        let name: String
        let expiresAt: Date
        var text: String { "An agent wants to use a banked reset on \(name)" }
    }

    private final class Operation {
        let request: CodexResetRequest
        let prompt: Prompt
        var waiters: [CheckedContinuation<ResetReport, Never>] = []
        var expiry: Task<Void, Never>?
        var running = false

        init(request: CodexResetRequest, prompt: Prompt) {
            self.request = request
            self.prompt = prompt
        }
    }

    static let forceOffText = "Turn on 'Let the command line use banked resets without asking' in Settings to use --force"
    static let promptLifetime: TimeInterval = 10 * 60
    @Published private(set) var prompts: [CodexAccountID: Prompt] = [:]
    var allowForce: () -> Bool = { false }
    var accountName: (CodexAccountID) -> String = { AccountRef($0).headingTitle }
    var post: (VigilNotification) -> Void = { _ in }
    var remove: (String) -> Void = { _ in }
    var now: () -> Date = Date.init
    /// Tests replace the wait; they never sleep ten minutes or contact a provider.
    var waitForExpiry: () async throws -> Void = { try await Task.sleep(for: .seconds(600)) }

    private unowned let store: CodexUsageStore
    private var operations: [CodexAccountID: Operation] = [:]
    private var subscription: AnyCancellable?

    init(store: CodexUsageStore) {
        self.store = store
        subscription = store.$resetStatus.sink { [weak self] statuses in
            guard let self else { return }
            for (account, status) in statuses {
                if self.operations[account]?.running == true, let report = status.report {
                    self.finish(account, ResetReport(message: report.statusText, success: report.isSuccess))
                }
            }
        }
    }

    func request(_ account: CodexAccountID, force: Bool) async -> ResetReport {
        if force, !allowForce() { return ResetReport(message: Self.forceOffText) }
        if operations[account] == nil {
            do {
                guard try await store.waitForRefresh(account) else {
                    return ResetReport(message: "Still refreshing after 60 seconds; try again")
                }
            } catch { return ResetReport(message: "Declined") }
        }
        if Task.isCancelled { return ResetReport(message: "Declined") }
        if force, !allowForce() { return ResetReport(message: Self.forceOffText) }
        if operations[account] == nil {
            switch store.resetAvailability(account) {
            case .hidden: return ResetReport(message: "No reset available")
            case .disabled(let reason): return ResetReport(message: reason)
            case .available(let request):
                let prompt = Prompt(id: "cli-reset-\(UUID().uuidString)", name: accountName(account),
                                    expiresAt: now().addingTimeInterval(Self.promptLifetime))
                operations[account] = Operation(request: request, prompt: prompt)
            }
        }
        return await withCheckedContinuation { continuation in
            guard let operation = operations[account] else {
                continuation.resume(returning: ResetReport(message: "Declined"))
                return
            }
            operation.waiters.append(continuation)
            if operation.running { return }
            if force {
                start(account)
            } else if prompts[account] == nil {
                prompts[account] = operation.prompt
                post(.bankedResetPrompt(id: operation.prompt.id, name: operation.prompt.name))
                let wait = waitForExpiry
                let id = operation.prompt.id
                operation.expiry = Task { [weak self] in
                    do { try await wait() } catch { return }
                    self?.expire(account, id: id)
                }
            }
        }
    }

    func respond(_ account: CodexAccountID, accepted: Bool) {
        guard let prompt = prompts[account] else { return }
        if now() >= prompt.expiresAt { expire(account, id: prompt.id); return }
        if accepted { start(account) } else { finish(account, ResetReport(message: "Declined")) }
    }

    /// Notification ids bind actions to one prompt, so a delivered old banner cannot approve a newer one.
    func notificationClick(_ click: String) -> Bool {
        let yes = VigilNotification.resetYesClick
        let no = VigilNotification.resetNoClick
        guard click.hasPrefix(yes) || click.hasPrefix(no) else { return false }
        let accepted = click.hasPrefix(yes)
        let id = String(click.dropFirst(accepted ? yes.count : no.count))
        if let account = prompts.first(where: { $0.value.id == id })?.key { respond(account, accepted: accepted) }
        return true
    }

    func declinePrompts() {
        for account in Array(prompts.keys) { finish(account, ResetReport(message: "Declined")) }
    }

    func expire(_ account: CodexAccountID, id: String) {
        guard prompts[account]?.id == id else { return }
        finish(account, ResetReport(message: "No answer in 10 min"))
    }

    private func start(_ account: CodexAccountID) {
        guard let operation = operations[account], !operation.running else { return }
        operation.expiry?.cancel()
        prompts[account] = nil
        remove(operation.prompt.id)
        operation.running = true
        if !store.useReset(operation.request) {
            let message: String
            if case .disabled(let reason) = store.resetAvailability(account) { message = reason }
            else { message = CodexResetReport(outcome: .targetChanged).statusText }
            finish(account, ResetReport(message: message))
        }
    }

    private func finish(_ account: CodexAccountID, _ report: ResetReport) {
        guard let operation = operations.removeValue(forKey: account) else { return }
        operation.expiry?.cancel()
        prompts[account] = nil
        remove(operation.prompt.id)
        for waiter in operation.waiters { waiter.resume(returning: report) }
    }
}
