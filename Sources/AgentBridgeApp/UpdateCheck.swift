import AgentBridgeCore
import AppKit
import SwiftUI

/// The answer to "Check for Updates…". One request for each click; nothing
/// checks by itself, and nothing is downloaded or installed.
@MainActor
@Observable
final class UpdateCheckModel {
    static let shared = UpdateCheckModel()
    static let windowID = "updates"

    enum State: Equatable {
        case notChecked
        case checking
        case checked(UpdateCheckResult)
        case failed(String)
    }

    private(set) var state = State.notChecked
    @ObservationIgnored private let read: @Sendable () async throws -> UpdateCheckResult

    init(read: @escaping @Sendable () async throws -> UpdateCheckResult = { try await UpdateChecker().check() }) {
        self.read = read
    }

    /// Clicking again while a check runs does not start another.
    func check() {
        guard state != .checking else { return }
        state = .checking
        Task { @MainActor [read] in
            do { state = .checked(try await read()) }
            catch { state = .failed(error.localizedDescription) }
        }
    }

    static func message(for result: UpdateCheckResult) -> String {
        switch result {
        case .upToDate: "AgentBridge is up to date."
        case .newerVersion: "A newer version of AgentBridge is available."
        case .aheadOfRelease: "This build is newer than the latest release."
        }
    }
}

/// "Check for Updates…" in the app menu.
struct UpdateCheckCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppLanguage.preferenceKey) private var languageCode = AppLanguage.english.rawValue

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(AppLocalization.display("Check for Updates…", language: AppLanguage(rawValue: languageCode) ?? .saved)) {
                openWindow(id: UpdateCheckModel.windowID)
                UpdateCheckModel.shared.check()
            }
        }
    }
}

/// What the check found. The window can come back at launch, but it checks
/// only when the user clicks.
struct UpdateCheckView: View {
    var model = UpdateCheckModel.shared
    @AppStorage(AppLanguage.preferenceKey) private var languageCode = AppLanguage.english.rawValue

    private var language: AppLanguage { AppLanguage(rawValue: languageCode) ?? .saved }

    private func localized(_ text: String) -> String { AppLocalization.display(text, language: language) }

    private func localizedFormat(_ format: String, _ arguments: CVarArg...) -> String {
        String(format: localized(format), locale: language.locale, arguments: arguments)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.state {
            case .notChecked:
                Text(localized("Asks GitHub once for the latest release. Nothing is downloaded or installed."))
            case .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text(localized("Asking GitHub for the latest release…"))
                }
            case .failed(let reason):
                Text(localized("Could not check for a newer version.")).font(.headline)
                Text(localized(reason)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            case .checked(let result):
                found(result)
            }
            Spacer(minLength: 0)
            HStack {
                if case .checked(let result) = model.state {
                    Button(localized("Open Release Page")) { NSWorkspace.shared.open(result.release.pageURL) }
                }
                Spacer()
                Button(localized("Check Now")) { model.check() }
                    .disabled(model.state == .checking)
            }
        }
        .padding(20)
        .frame(minWidth: 440, idealWidth: 520, minHeight: 200)
        .navigationTitle(localized("AgentBridge Updates"))
        .environment(\.locale, language.locale)
    }

    @ViewBuilder
    private func found(_ result: UpdateCheckResult) -> some View {
        Text(localized(UpdateCheckModel.message(for: result))).font(.headline)
        Text(localizedFormat("This version: %@ · latest release: %@", AppVersion.marketing, result.release.version))
            .font(.callout).foregroundStyle(.secondary)
        if case .newerVersion(let release) = result {
            if !release.notes.isEmpty {
                ScrollView {
                    Text(verbatim: release.notes)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 160, idealHeight: 260)
            }
            Text(localized("AgentBridge does not update itself. Download the new version from its release page."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
