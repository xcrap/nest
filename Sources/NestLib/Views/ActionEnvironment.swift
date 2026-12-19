import SwiftUI

@MainActor
public protocol UpdateChecking: AnyObject {
    func checkForUpdates()
}

private struct ActionProcessControllerKey: EnvironmentKey {
    static let defaultValue: ProcessController? = nil
}

public extension EnvironmentValues {
    /// The app owns Sparkle. A missing action means it cannot accept a manual check.
    @Entry var updateChecker: (any UpdateChecking)? = nil

    /// The process controller, for reading service state when an action runs. Unlike
    /// `@EnvironmentObject`, reading it does not re-render the view on every status change.
    var actionProcessController: ProcessController? {
        get { self[ActionProcessControllerKey.self] }
        set { self[ActionProcessControllerKey.self] = newValue }
    }
}
