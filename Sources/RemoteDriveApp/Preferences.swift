import Combine
import RemoteDriveCore

/// SwiftUI wrapper around `AppPreferences`: every change is written to
/// `UserDefaults` immediately, so the next launch (and the CLI) sees it.
@MainActor
final class PreferencesModel: ObservableObject {
    static let shared = PreferencesModel()

    @Published var values: AppPreferences {
        didSet { values.save() }
    }

    private init() {
        values = AppPreferences.load()
    }

    func reset() {
        values = .default
    }
}
