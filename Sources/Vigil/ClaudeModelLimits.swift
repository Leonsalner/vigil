import Foundation

/// The Claude › Model limits setting (1.0 scope amendment).
public enum ClaudeModelLimitsSetting: String, CaseIterable, Sendable {
    case automatic
    case hidden
    case textOnly
    case fullBars
}

/// How per-model Claude limits are shown. An account "reports model limits" when the current
/// row's `models` is non-empty, retained windows included; there is no plan-name detection.
public enum ClaudeModelLimitsPresentation: Equatable, Sendable {
    case hidden
    case textOnly(count: Int)
    case fullBars([ClaudeModelWindow])

    public static func resolve(_ setting: ClaudeModelLimitsSetting, models: [ClaudeModelWindow]) -> Self {
        guard !models.isEmpty else { return .hidden }
        switch setting {
        case .automatic, .fullBars: return .fullBars(models)
        case .hidden: return .hidden
        case .textOnly: return .textOnly(count: models.count)
        }
    }
}
