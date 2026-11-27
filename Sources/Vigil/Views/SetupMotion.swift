import Observation
import SwiftUI

enum SetupNavigationDirection: Int, Equatable, Sendable {
    case backward = -1
    case forward = 1
}

/// Pure constants and curves for SU1 onboarding motion.
enum SetupMotionPolicy {
    static let pageTransitionDuration: TimeInterval = 0.20
    static let ornamentMoveDuration: TimeInterval = 0.42
    static let welcomeLiftDuration: TimeInterval = 0.56
    static let welcomePartReturnDelay: Duration = .milliseconds(180)
    static let welcomePartReturnDuration: TimeInterval = 0.44
    static let welcomeEntranceFrameDelay: Duration = .milliseconds(16)
    static let breathingCycleDuration: TimeInterval = 6.0
    static let breathingMaxDuration: TimeInterval = 60.0
    static let breathingMinOpacity: Double = 0.04
    static let breathingMaxOpacity: Double = 0.14
    static let breathingEdgeFadeDuration: TimeInterval = 0.4

    static let headerShiftDistance: CGFloat = 9
    static let incomingFormStartOpacity: Double = 0.25

    static let welcomeLiftOffset: CGFloat = 7
    static let welcomeInitialScale: CGFloat = 0.94
    static let welcomeInitialOpacity: Double = 0.88
    static let entrancePartBright = CGSize(width: -14, height: -10)
    static let entrancePartLower = CGSize(width: 14, height: 8)
    static let entranceSeamOpacity: Double = 0.90

    static let navigationFanDuration: TimeInterval = 0.12
    static let navigationFanReturnDelay: Duration = .milliseconds(120)
    static let navigationFanReturnDuration: TimeInterval = 0.26
    static let navigationFanBrightX: CGFloat = 18
    static let navigationFanBrightY: CGFloat = -6
    static let navigationFanLowerXFactor: CGFloat = -0.6
    static let navigationFanLowerY: CGFloat = 6
    static let navigationFanSeamOpacity: Double = 0.72

    static let pageTransitionAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: pageTransitionDuration)
    static let ornamentMoveAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: ornamentMoveDuration)
    static let doneStripAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: 0.30)
    static let welcomeLiftAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: welcomeLiftDuration)
    static let welcomePartReturnAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: welcomePartReturnDuration)
    static let fanOutAnimation = Animation.easeOut(duration: navigationFanDuration)
    static let fanReturnAnimation = Animation.timingCurve(0.2, 0.8, 0.2, 1.0, duration: navigationFanReturnDuration)

    /// Subtle internal glow bounded to `[0, breathingMaxOpacity]` over `[0, breathingMaxDuration)`.
    static func breathingOpacity(elapsed: TimeInterval) -> Double {
        guard elapsed >= 0, elapsed < breathingMaxDuration else { return 0 }
        let wave = 0.5 - 0.5 * cos(2 * .pi * elapsed / breathingCycleDuration)
        let base = breathingMinOpacity + (breathingMaxOpacity - breathingMinOpacity) * wave
        let edge: Double
        if elapsed < breathingEdgeFadeDuration {
            edge = elapsed / breathingEdgeFadeDuration
        } else if elapsed > breathingMaxDuration - breathingEdgeFadeDuration {
            edge = max(0, (breathingMaxDuration - elapsed) / breathingEdgeFadeDuration)
        } else {
            edge = 1
        }
        return base * edge
    }
}

/// Direction-aware header transition: shifts incoming title/subtitle ~9 pt toward travel direction
/// while fading outgoing header in place with hit-testing and accessibility disabled.
struct SetupHeaderTransition: Transition {
    let offsetX: CGFloat

    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .offset(x: phase == .willAppear ? offsetX : 0)
            .opacity(phase.isIdentity ? 1 : 0)
            .allowsHitTesting(phase != .didDisappear)
            .accessibilityHidden(phase == .didDisappear)
    }
}

/// In-place form crossfade: zero translation, incoming controls legible and operable from frame 0,
/// outgoing controls excluded from pointer input and accessibility.
struct SetupFormTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        let opacity: Double = switch phase {
        case .willAppear: SetupMotionPolicy.incomingFormStartOpacity
        case .identity: 1
        case .didDisappear: 0
        }
        return content
            .opacity(opacity)
            .allowsHitTesting(phase != .didDisappear)
            .accessibilityHidden(phase == .didDisappear)
    }
}

/// Coordinates decorative Lantern entrance, bounded Welcome breathing, working-page directional
/// flame fan, and ordered cancellation across window lifecycle and Reduce Motion changes.
/// Never mutates `SetupFlow` or `SettingsStore`.
@MainActor
@Observable
final class SetupMotionController {
    typealias Sleep = @MainActor (Duration) async throws -> Void

    private(set) var activePage: SetupFlow.Page = .welcome
    private(set) var lastDirection: SetupNavigationDirection = .forward

    private(set) var welcomeLift: CGFloat = 0
    private(set) var welcomeScale: CGFloat = 1
    private(set) var welcomeOpacity: Double = 1
    private(set) var brightPlaneOffset: CGSize = .zero
    private(set) var lowerPlaneOffset: CGSize = .zero
    private(set) var seamOpacity: Double = 0
    private(set) var isPlayingEntrance: Bool = false
    private(set) var isBreathing: Bool = false

    private(set) var presentationID: UInt64 = 0
    private(set) var motionGeneration: UInt64 = 0
    private(set) var hasSettledWelcomeInPresentation: Bool = false
    private(set) var isWindowPresented: Bool = false
    private(set) var isWindowKey: Bool = false
    private(set) var isWindowOccluded: Bool = false
    private(set) var reduceMotion: Bool = false

    @ObservationIgnored private var breathingStartDate: Date?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private var entranceTask: Task<Void, Never>?
    @ObservationIgnored private var fanTask: Task<Void, Never>?
    @ObservationIgnored private var breathingCapTask: Task<Void, Never>?

    init(
        now: @escaping () -> Date = Date.init,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    var headerInsertionOffsetX: CGFloat {
        guard !reduceMotion else { return 0 }
        return CGFloat(lastDirection.rawValue) * SetupMotionPolicy.headerShiftDistance
    }

    func breathingElapsed(at date: Date) -> TimeInterval {
        guard isBreathing, let start = breathingStartDate else { return -1 }
        return date.timeIntervalSince(start)
    }

    /// Starts a fresh setup presentation when opening a previously closed window.
    func preparePresentation(page: SetupFlow.Page = .welcome) {
        cancelAllTasks()
        presentationID &+= 1
        motionGeneration &+= 1
        activePage = page
        lastDirection = .forward
        isWindowPresented = true
        hasSettledWelcomeInPresentation = (page != .welcome)
        snapToSettled()
        startWelcomeIfEligible()
    }

    func syncWindowState(isKey: Bool, isVisible: Bool) {
        isWindowKey = isKey
        isWindowOccluded = !isVisible
        if isKey && isVisible {
            startWelcomeIfEligible()
        } else {
            stopWelcomeMotionAndSettle()
        }
    }

    func windowKeyChanged(_ isKey: Bool) {
        isWindowKey = isKey
        if isKey {
            startWelcomeIfEligible()
        } else {
            stopWelcomeMotionAndSettle()
        }
    }

    func windowOcclusionChanged(isVisible: Bool) {
        isWindowOccluded = !isVisible
        if isVisible {
            startWelcomeIfEligible()
        } else {
            stopWelcomeMotionAndSettle()
        }
    }

    func windowClosed() {
        isWindowPresented = false
        isWindowKey = false
        isWindowOccluded = false
        cancelAllTasks()
        motionGeneration &+= 1
        snapToSettled()
    }

    /// Applies Reduce Motion changes immediately, including mid-animation.
    func setReduceMotion(_ enabled: Bool) {
        guard reduceMotion != enabled else { return }
        reduceMotion = enabled
        if enabled {
            if isWindowPresented && activePage == .welcome {
                hasSettledWelcomeInPresentation = true
            }
            cancelAllTasks()
            motionGeneration &+= 1
            snapToSettled()
        }
    }

    /// Sets direction synchronously before SwiftUI evaluates the page transition.
    func willNavigate(from oldPage: SetupFlow.Page, to newPage: SetupFlow.Page) {
        guard oldPage != newPage else { return }
        lastDirection = newPage.rawValue > oldPage.rawValue ? .forward : .backward
    }

    /// Handles page navigation cues, Welcome stop/settled policy, and ordered cancellation.
    func didNavigate(from oldPage: SetupFlow.Page, to newPage: SetupFlow.Page) {
        // Reopening can deliver the flow's restart after the new presentation is already key.
        guard oldPage != newPage, activePage != newPage else { return }
        let direction: SetupNavigationDirection = newPage.rawValue > oldPage.rawValue ? .forward : .backward
        lastDirection = direction
        activePage = newPage
        if oldPage == .welcome {
            hasSettledWelcomeInPresentation = true
        }
        cancelAllTasks()
        motionGeneration &+= 1
        let gen = motionGeneration
        isPlayingEntrance = false
        isBreathing = false
        breathingStartDate = nil

        if reduceMotion {
            snapToSettled()
            return
        }

        // Welcome entrance offsets never persist onto working/Done pages or Welcome return. At rest
        // this is skipped: a no-animation update here can cancel the ornament's move.
        if welcomeLift != 0 || welcomeScale != 1 || welcomeOpacity != 1 {
            performWithoutAnimation {
                welcomeLift = 0
                welcomeScale = 1
                welcomeOpacity = 1
            }
        }

        if newPage == .welcome || newPage == .done || oldPage == .welcome {
            withAnimation(SetupMotionPolicy.fanReturnAnimation) {
                brightPlaneOffset = .zero
                lowerPlaneOffset = .zero
                seamOpacity = 0
            }
            return
        }

        // Working page directional plane fan (retarged immediately on rapid Back/Continue).
        let dx = CGFloat(direction.rawValue) * SetupMotionPolicy.navigationFanBrightX
        withAnimation(SetupMotionPolicy.fanOutAnimation) {
            brightPlaneOffset = CGSize(width: dx, height: SetupMotionPolicy.navigationFanBrightY)
            lowerPlaneOffset = CGSize(width: dx * SetupMotionPolicy.navigationFanLowerXFactor,
                                      height: SetupMotionPolicy.navigationFanLowerY)
            seamOpacity = SetupMotionPolicy.navigationFanSeamOpacity
        }

        fanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(SetupMotionPolicy.navigationFanReturnDelay)
            } catch {
                return
            }
            guard !Task.isCancelled, self.motionGeneration == gen, !self.reduceMotion else { return }
            withAnimation(SetupMotionPolicy.fanReturnAnimation) {
                self.brightPlaneOffset = .zero
                self.lowerPlaneOffset = .zero
                self.seamOpacity = 0
            }
        }
    }

    private func startWelcomeIfEligible() {
        guard isWindowPresented, isWindowKey, !isWindowOccluded,
              activePage == .welcome, !hasSettledWelcomeInPresentation
        else { return }

        if reduceMotion {
            hasSettledWelcomeInPresentation = true
            snapToSettled()
            return
        }

        guard !isPlayingEntrance else { return }
        cancelAllTasks()
        motionGeneration &+= 1
        let gen = motionGeneration
        let pres = presentationID
        isPlayingEntrance = true
        isBreathing = false
        breathingStartDate = nil

        performWithoutAnimation {
            welcomeLift = SetupMotionPolicy.welcomeLiftOffset
            welcomeScale = SetupMotionPolicy.welcomeInitialScale
            welcomeOpacity = SetupMotionPolicy.welcomeInitialOpacity
            brightPlaneOffset = SetupMotionPolicy.entrancePartBright
            lowerPlaneOffset = SetupMotionPolicy.entrancePartLower
            seamOpacity = SetupMotionPolicy.entranceSeamOpacity
        }

        entranceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(SetupMotionPolicy.welcomeEntranceFrameDelay)
            } catch {
                return
            }
            guard self.isCurrentWelcomeRun(generation: gen, presentation: pres) else { return }
            withAnimation(SetupMotionPolicy.welcomeLiftAnimation) {
                self.welcomeLift = 0
                self.welcomeScale = 1
                self.welcomeOpacity = 1
            }

            do {
                try await self.sleep(SetupMotionPolicy.welcomePartReturnDelay)
            } catch {
                return
            }
            guard self.isCurrentWelcomeRun(generation: gen, presentation: pres) else { return }
            withAnimation(SetupMotionPolicy.welcomePartReturnAnimation) {
                self.brightPlaneOffset = .zero
                self.lowerPlaneOffset = .zero
                self.seamOpacity = 0
            }

            do {
                try await self.sleep(.milliseconds(Int(SetupMotionPolicy.welcomePartReturnDuration * 1000)))
            } catch {
                return
            }
            guard self.isCurrentWelcomeRun(generation: gen, presentation: pres) else { return }
            self.isPlayingEntrance = false
            self.hasSettledWelcomeInPresentation = true
            self.startBreathing(generation: gen, presentation: pres)
        }
    }

    private func startBreathing(generation gen: UInt64, presentation pres: UInt64) {
        guard isCurrentWelcomeRun(generation: gen, presentation: pres) else { return }
        breathingStartDate = now()
        isBreathing = true
        breathingCapTask?.cancel()
        breathingCapTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(.seconds(SetupMotionPolicy.breathingMaxDuration))
            } catch {
                return
            }
            guard !Task.isCancelled, self.motionGeneration == gen, self.presentationID == pres else { return }
            self.isBreathing = false
            self.breathingStartDate = nil
        }
    }

    private func stopWelcomeMotionAndSettle() {
        guard isPlayingEntrance || isBreathing else { return }
        // A brief Dock focus handoff can interrupt the opening before it settles.
        cancelAllTasks()
        motionGeneration &+= 1
        snapToSettled()
    }

    private func isCurrentWelcomeRun(generation gen: UInt64, presentation pres: UInt64) -> Bool {
        !Task.isCancelled
            && motionGeneration == gen
            && presentationID == pres
            && isWindowPresented
            && isWindowKey
            && !isWindowOccluded
            && activePage == .welcome
            && !reduceMotion
    }

    private func cancelAllTasks() {
        entranceTask?.cancel()
        entranceTask = nil
        fanTask?.cancel()
        fanTask = nil
        breathingCapTask?.cancel()
        breathingCapTask = nil
    }

    private func snapToSettled() {
        performWithoutAnimation {
            welcomeLift = 0
            welcomeScale = 1
            welcomeOpacity = 1
            brightPlaneOffset = .zero
            lowerPlaneOffset = .zero
            seamOpacity = 0
            isPlayingEntrance = false
            isBreathing = false
            breathingStartDate = nil
        }
    }

    private func performWithoutAnimation(_ body: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, body)
    }
}
