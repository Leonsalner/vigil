import AppKit
import Foundation
import Testing
@testable import Vigil

@MainActor
private final class DeterministicMotionClock {
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    private var waiters: [(id: UUID, duration: Duration, continuation: CheckedContinuation<Void, any Error>)] = []

    func now() -> Date { current }

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append((id, duration, continuation))
            }
        } onCancel: {
            Task { @MainActor in
                self.cancel(id)
            }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    var pendingCount: Int { waiters.count }

    func advance(seconds: TimeInterval) {
        current = current.addingTimeInterval(seconds)
    }

    func flushYields() async {
        for _ in 0..<4 { await Task.yield() }
    }

    /// Resumes the oldest pending sleep waiter and advances the clock by its duration.
    func stepNext() async {
        await flushYields()
        guard !waiters.isEmpty else { return }
        let waiter = waiters.removeFirst()
        let secs = Double(waiter.duration.components.seconds) + Double(waiter.duration.components.attoseconds) / 1e18
        current = current.addingTimeInterval(secs)
        waiter.continuation.resume()
        await flushYields()
    }
}

@MainActor
@Suite("Setup onboarding motion (SU1)")
struct SetupMotionTests {
    @Test("Subtle breathing curve is bounded to 6 s cycles and stops at 60 s")
    func breathingCurveBounds() {
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: -0.1) == 0)
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: 0) == 0)
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: 3.0) == SetupMotionPolicy.breathingMaxOpacity)
        #expect(abs(SetupMotionPolicy.breathingOpacity(elapsed: 6.0) - SetupMotionPolicy.breathingMinOpacity) < 0.0001)
        #expect(abs(SetupMotionPolicy.breathingOpacity(elapsed: 9.0) - SetupMotionPolicy.breathingMaxOpacity) < 0.0001)
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: 60.0) == 0)
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: 120.0) == 0)

        for step in 0...600 {
            let t = Double(step) * 0.1
            let opacity = SetupMotionPolicy.breathingOpacity(elapsed: t)
            #expect(opacity >= 0 && opacity <= SetupMotionPolicy.breathingMaxOpacity + 0.0001, "at \(t)s: \(opacity)")
        }
    }

    @Test("Welcome plays flat Lantern entrance once, settles into bounded breathing, and caps at 60 s")
    func welcomeEntranceAndBreathingCap() async {
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)

        motion.preparePresentation(page: .welcome)
        // Hidden / non-key window stays settled until key and visible.
        #expect(!motion.isPlayingEntrance && !motion.isBreathing)

        motion.syncWindowState(isKey: true, isVisible: true)
        #expect(motion.isPlayingEntrance)
        #expect(motion.welcomeLift == SetupMotionPolicy.welcomeLiftOffset)
        #expect(motion.welcomeScale == SetupMotionPolicy.welcomeInitialScale)
        #expect(motion.brightPlaneOffset == SetupMotionPolicy.entrancePartBright)
        #expect(motion.lowerPlaneOffset == SetupMotionPolicy.entrancePartLower)
        #expect(motion.seamOpacity == SetupMotionPolicy.entranceSeamOpacity)

        // Frame yield -> lift completes.
        await clock.stepNext()
        #expect(motion.welcomeLift == 0)
        #expect(motion.welcomeScale == 1)
        #expect(motion.welcomeOpacity == 1)
        #expect(motion.brightPlaneOffset == SetupMotionPolicy.entrancePartBright)

        // Part-return delay -> planes close and amber seam fades.
        await clock.stepNext()
        #expect(motion.brightPlaneOffset == .zero)
        #expect(motion.lowerPlaneOffset == .zero)
        #expect(motion.seamOpacity == 0)

        // Entrance finishes -> subtle bounded breathing begins.
        await clock.stepNext()
        #expect(!motion.isPlayingEntrance)
        #expect(motion.isBreathing)
        clock.advance(seconds: 3.0)
        #expect(abs(motion.breathingElapsed(at: clock.now()) - 3.0) < 0.001)
        #expect(SetupMotionPolicy.breathingOpacity(elapsed: motion.breathingElapsed(at: clock.now())) == SetupMotionPolicy.breathingMaxOpacity)

        // 60 s cap -> breathing stops automatically.
        await clock.stepNext()
        #expect(!motion.isBreathing)
        #expect(motion.breathingElapsed(at: clock.now()) < 0)
        #expect(clock.pendingCount == 0)
    }

    @Test("Returning to Welcome during the same presentation shows settled art; reopening plays a fresh entrance")
    func welcomeReturnVsReopen() async {
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)

        motion.preparePresentation(page: .welcome)
        motion.syncWindowState(isKey: true, isVisible: true)
        await clock.stepNext()
        await clock.stepNext()
        await clock.stepNext()
        #expect(motion.isBreathing)

        // Navigate away -> stops breathing.
        motion.willNavigate(from: .welcome, to: .accounts)
        motion.didNavigate(from: .welcome, to: .accounts)
        #expect(!motion.isBreathing && !motion.isPlayingEntrance)

        // Return to Welcome during the same presentation -> settled art (no entrance, no breathing).
        motion.willNavigate(from: .accounts, to: .welcome)
        motion.didNavigate(from: .accounts, to: .welcome)
        await clock.flushYields()
        #expect(!motion.isPlayingEntrance && !motion.isBreathing)
        #expect(motion.welcomeLift == 0 && motion.brightPlaneOffset == .zero && motion.seamOpacity == 0)
        #expect(clock.pendingCount == 0)

        // Close and reopen -> fresh presentation plays entrance again.
        motion.windowClosed()
        motion.preparePresentation(page: .welcome)
        motion.syncWindowState(isKey: true, isVisible: true)
        #expect(motion.isPlayingEntrance)
        #expect(motion.brightPlaneOffset == SetupMotionPolicy.entrancePartBright)
        motion.windowClosed()
    }

    @Test("A delayed page observation from reopening cannot interrupt the fresh Welcome entrance")
    func reopenedWelcomeIgnoresRestartObservation() async {
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)

        motion.preparePresentation(page: .done)
        motion.windowClosed()
        motion.preparePresentation()
        motion.windowKeyChanged(true)
        motion.didNavigate(from: .done, to: .welcome)
        await clock.flushYields()

        #expect(motion.isPlayingEntrance)
        #expect(motion.brightPlaneOffset == SetupMotionPolicy.entrancePartBright)
        #expect(clock.pendingCount == 1)
        motion.windowClosed()
        await clock.flushYields()
    }

    @Test("An initial Dock focus handoff can interrupt and replay Welcome before the entrance settles")
    func interruptedEntranceCanReplayOnKeyGain() async {
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)

        motion.preparePresentation()
        motion.windowKeyChanged(true)
        await clock.flushYields()
        motion.windowKeyChanged(false)
        #expect(!motion.isPlayingEntrance)
        #expect(motion.brightPlaneOffset == .zero)
        motion.windowKeyChanged(true)
        await clock.flushYields()

        #expect(motion.isPlayingEntrance)
        #expect(motion.brightPlaneOffset == SetupMotionPolicy.entrancePartBright)
        #expect(clock.pendingCount == 1)
        motion.windowClosed()
        await clock.flushYields()
    }

    @Test("Breathing stops immediately on key loss, full occlusion, and window close")
    func breathingStopTriggers() async {
        enum Trigger { case resignKey, occlude, close }
        for trigger in [Trigger.resignKey, .occlude, .close] {
            let clock = DeterministicMotionClock()
            let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)
            motion.preparePresentation(page: .welcome)
            motion.syncWindowState(isKey: true, isVisible: true)
            await clock.stepNext()
            await clock.stepNext()
            await clock.stepNext()
            #expect(motion.isBreathing)

            switch trigger {
            case .resignKey: motion.windowKeyChanged(false)
            case .occlude: motion.windowOcclusionChanged(isVisible: false)
            case .close: motion.windowClosed()
            }
            await clock.flushYields()
            #expect(!motion.isBreathing && !motion.isPlayingEntrance)
            #expect(clock.pendingCount == 0)

            // Regaining key/visibility without reopening stays settled.
            if trigger == .resignKey { motion.windowKeyChanged(true) }
            if trigger == .occlude { motion.windowOcclusionChanged(isVisible: true) }
            #expect(!motion.isBreathing && !motion.isPlayingEntrance)
        }
    }

    @Test("Rapid Back/Continue retargets direction immediately and cancels superseded fan timers")
    func rapidNavigationRetargeting() async {
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)
        motion.preparePresentation(page: .accounts)

        // Forward: Accounts -> Command-line tool.
        motion.willNavigate(from: .accounts, to: .commandLine)
        #expect(motion.lastDirection == .forward)
        #expect(motion.headerInsertionOffsetX == SetupMotionPolicy.headerShiftDistance)
        motion.didNavigate(from: .accounts, to: .commandLine)
        #expect(motion.brightPlaneOffset.width == SetupMotionPolicy.navigationFanBrightX)
        #expect(motion.lowerPlaneOffset.width < 0)
        #expect(motion.seamOpacity == SetupMotionPolicy.navigationFanSeamOpacity)
        await clock.flushYields()
        #expect(clock.pendingCount == 1)

        // Rapid forward again before fan settles: Command-line -> Closed lid.
        motion.willNavigate(from: .commandLine, to: .closedLid)
        motion.didNavigate(from: .commandLine, to: .closedLid)
        await clock.flushYields()
        #expect(clock.pendingCount == 1, "Superseded fan task must be cancelled")
        #expect(motion.brightPlaneOffset.width == SetupMotionPolicy.navigationFanBrightX)

        // Rapid Back immediately: Closed lid -> Command-line.
        motion.willNavigate(from: .closedLid, to: .commandLine)
        #expect(motion.lastDirection == .backward)
        #expect(motion.headerInsertionOffsetX == -SetupMotionPolicy.headerShiftDistance)
        motion.didNavigate(from: .closedLid, to: .commandLine)
        await clock.flushYields()
        #expect(clock.pendingCount == 1)
        #expect(motion.brightPlaneOffset.width == -SetupMotionPolicy.navigationFanBrightX)
        #expect(motion.lowerPlaneOffset.width > 0)

        // Latest fan settles cleanly back to rest.
        await clock.stepNext()
        #expect(motion.brightPlaneOffset == .zero)
        #expect(motion.lowerPlaneOffset == .zero)
        #expect(motion.seamOpacity == 0)
        #expect(clock.pendingCount == 0)

        // Forward into Done docks with closed planes and no fan timer.
        motion.willNavigate(from: .notifications, to: .done)
        motion.didNavigate(from: .notifications, to: .done)
        await clock.flushYields()
        #expect(motion.brightPlaneOffset == .zero && motion.lowerPlaneOffset == .zero && motion.seamOpacity == 0)
        #expect(clock.pendingCount == 0)
    }

    @Test("Reduce Motion keeps Welcome settled and snaps mid-animation entrance, breathing, and fan immediately")
    func reduceMotionSettledAndMidAnimation() async {
        // 1. Reduce Motion already on before presentation -> static Welcome, zero header shift.
        let settledClock = DeterministicMotionClock()
        let settled = SetupMotionController(now: settledClock.now, sleep: settledClock.sleep)
        settled.setReduceMotion(true)
        settled.preparePresentation(page: .welcome)
        settled.syncWindowState(isKey: true, isVisible: true)
        #expect(!settled.isPlayingEntrance && !settled.isBreathing)
        #expect(settled.welcomeLift == 0 && settled.brightPlaneOffset == .zero && settled.seamOpacity == 0)
        settled.willNavigate(from: .accounts, to: .commandLine)
        settled.didNavigate(from: .accounts, to: .commandLine)
        #expect(settled.headerInsertionOffsetX == 0)
        #expect(settled.brightPlaneOffset == .zero && settled.seamOpacity == 0)
        #expect(settledClock.pendingCount == 0)

        // 2. Mid-entrance Reduce Motion toggle -> cancels tasks and snaps immediately.
        let midClock = DeterministicMotionClock()
        let mid = SetupMotionController(now: midClock.now, sleep: midClock.sleep)
        mid.preparePresentation(page: .welcome)
        mid.syncWindowState(isKey: true, isVisible: true)
        #expect(mid.isPlayingEntrance && mid.brightPlaneOffset != .zero)
        mid.setReduceMotion(true)
        await midClock.flushYields()
        #expect(!mid.isPlayingEntrance && !mid.isBreathing)
        #expect(mid.welcomeLift == 0 && mid.welcomeScale == 1 && mid.welcomeOpacity == 1)
        #expect(mid.brightPlaneOffset == .zero && mid.lowerPlaneOffset == .zero && mid.seamOpacity == 0)
        #expect(midClock.pendingCount == 0)

        // Turning Reduce Motion back off later during the same presentation does not replay Welcome.
        mid.setReduceMotion(false)
        #expect(!mid.isPlayingEntrance && !mid.isBreathing)

        // 3. Mid-fan Reduce Motion toggle -> snaps immediately and leaves no timer behind.
        mid.willNavigate(from: .accounts, to: .commandLine)
        mid.didNavigate(from: .accounts, to: .commandLine)
        #expect(mid.brightPlaneOffset.width == SetupMotionPolicy.navigationFanBrightX)
        mid.setReduceMotion(true)
        await midClock.flushYields()
        #expect(mid.headerInsertionOffsetX == 0)
        #expect(mid.brightPlaneOffset == .zero && mid.lowerPlaneOffset == .zero && mid.seamOpacity == 0)
        #expect(midClock.pendingCount == 0)
    }

    @Test("Setup samples Reduce Motion before the first key event and again on reopen")
    func reduceMotionOnPresentation() throws {
        let f = try SetupFixture()
        defer { f.stop() }
        var prefersReduceMotion = true
        let motion = SetupMotionController()
        let controller = SetupWindowController(
            settings: f.settings,
            notificationAccess: f.notificationAccess,
            environment: f.environment,
            motion: motion,
            openSettings: {},
            setPolicy: { _ in },
            presentWindow: { _ in },
            reduceMotionEnabled: { prefersReduceMotion }
        )
        let window = try #require(controller.window)
        let becameKey = Notification(name: NSWindow.didBecomeKeyNotification, object: window)
        let willClose = Notification(name: NSWindow.willCloseNotification, object: window)
        defer { controller.windowWillClose(willClose) }

        controller.show()
        controller.windowDidBecomeKey(becameKey)
        #expect(motion.reduceMotion)
        #expect(!motion.isPlayingEntrance && motion.seamOpacity == 0)

        controller.windowWillClose(willClose)
        prefersReduceMotion = false
        controller.show()
        controller.windowDidBecomeKey(becameKey)
        #expect(!motion.reduceMotion)
        #expect(motion.isPlayingEntrance)
    }

    @Test("SetupWindowController gates motion by window lifecycle without altering SetupFlow or settings")
    func windowControllerGating() async throws {
        let f = try SetupFixture()
        defer { f.stop() }
        let clock = DeterministicMotionClock()
        let motion = SetupMotionController(now: clock.now, sleep: clock.sleep)
        let controller = SetupWindowController(
            settings: f.settings,
            notificationAccess: f.notificationAccess,
            environment: f.environment,
            motion: motion,
            openSettings: {},
            setPolicy: { _ in },
            presentWindow: { _ in },
            reduceMotionEnabled: { false }
        )
        let window = try #require(controller.window)

        controller.show()
        #expect(controller.flow.page == .welcome)
        #expect(f.settings.setupPending)
        #expect(!motion.isPlayingEntrance, "Hidden test window is not key yet")

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(motion.isPlayingEntrance)

        controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
        await clock.flushYields()
        #expect(!motion.isPlayingEntrance && !motion.isBreathing)
        #expect(f.settings.setupPending, "Resigning key never marks setup done")

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(!f.settings.setupPending, "Closing the window marks setup done as before")
        #expect(clock.pendingCount == 0)

        // Reopening after close starts a fresh Welcome entrance once key again.
        controller.show()
        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        #expect(motion.isPlayingEntrance)
        // Full occlusion stops active Welcome motion immediately.
        controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window))
        await clock.flushYields()
        #expect(!motion.isPlayingEntrance && !motion.isBreathing)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(clock.pendingCount == 0)
    }
}
