import AgentBridgeCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentBridgeApp

@MainActor
final class LocalReasoningEffortPresentationTests: XCTestCase {
    private typealias Presentation = LocalReasoningEffortPresentation

    private let reported = LocalModelContextInfo(
        modelMaximumTokens: nil, loadedTokens: 4_096, isLoaded: true, reasoningEffortLevels: ["low", "medium", "high"]
    )
    private let unreported = LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: 4_096, isLoaded: true)

    private func makeModel(_ language: AppLanguage) throws -> AppModel {
        let model = try makeTestAppModel()
        model.appLanguage = language
        return model
    }

    func testCommonLevelsAreOfferedUntilTheServerReportsItsOwn() {
        XCTAssertEqual(Presentation.choices(info: nil), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(Presentation.choices(info: unreported), ["low", "medium", "high", "xhigh"])
        XCTAssertEqual(Presentation.choices(info: reported), ["none", "low", "medium", "high"])
    }

    func testTheLevelComesBeforeTheRemark() throws {
        let savedLanguage = AppLanguage.saved
        let english = try makeModel(.english)
        defer { english.appLanguage = savedLanguage }
        XCTAssertEqual(Presentation.label("medium", info: nil, model: english), "medium")
        XCTAssertEqual(Presentation.label("turbo", info: nil, model: english), "turbo (custom level)")
        XCTAssertEqual(Presentation.label("turbo", info: unreported, model: english), "turbo (custom level)")
        XCTAssertEqual(Presentation.label("turbo", info: reported, model: english), "turbo (not reported by the server)")

        english.appLanguage = .traditionalChinese
        XCTAssertEqual(Presentation.label("turbo", info: nil, model: english), "turbo（自訂強度）")
        XCTAssertEqual(Presentation.label("turbo", info: reported, model: english), "turbo（伺服器未回報）")
    }

    func testNoneIsNeverCalledACustomLevel() throws {
        let savedLanguage = AppLanguage.saved
        let model = try makeModel(.english)
        defer { model.appLanguage = savedLanguage }
        for info in [nil, unreported, reported] {
            model.appLanguage = .english
            XCTAssertEqual(Presentation.label("none", info: info, model: model), "none (thinking off)")
            model.appLanguage = .traditionalChinese
            XCTAssertEqual(Presentation.label("none", info: info, model: model), "none（關閉思考）")
        }
    }

    func testTheNoteSaysNotReportedOnlyAfterTheServerWasAsked() throws {
        let savedLanguage = AppLanguage.saved
        let model = try makeModel(.english)
        defer { model.appLanguage = savedLanguage }
        XCTAssertFalse(Presentation.note(info: nil, model: model).contains("did not report"))
        XCTAssertTrue(Presentation.note(info: nil, model: model).contains("Detect context size"))
        XCTAssertTrue(Presentation.note(info: unreported, model: model).contains("did not report"))
        XCTAssertTrue(Presentation.note(info: reported, model: model).contains("Reasoning choices come from"))

        model.appLanguage = .traditionalChinese
        XCTAssertTrue(Presentation.note(info: nil, model: model).contains("偵測上下文容量"))
        XCTAssertFalse(Presentation.note(info: nil, model: model).contains("沒有回報"))
        XCTAssertTrue(Presentation.note(info: unreported, model: model).contains("沒有回報"))
    }

    /// The settings are shown in the sidebar, where the picker used to cut
    /// "Not reported by the server: turbo" before the level.
    func testThePickerShowsTheWholeSelectedLevelInTheSidebar() throws {
        let savedLanguage = AppLanguage.saved
        let model = try makeModel(.english)
        defer { model.appLanguage = savedLanguage }
        model.settings.localModel = LocalModelSettings(
            backend: .openAICompatible, endpoint: "http://127.0.0.1:18080", model: "mock", reasoningEffort: "turbo"
        )
        model.localModelContextInfo = reported

        for (language, title) in [(AppLanguage.english, "turbo (not reported by the server)"), (.traditionalChinese, "turbo（伺服器未回報）")] {
            model.appLanguage = language
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 264, height: 1_400), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: LocalModelSettingsSection(model: model).frame(width: 264, height: 1_400, alignment: .top))
            host.sizingOptions = []
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            drainMainQueue()
            host.layoutSubtreeIfNeeded()

            let popUp = try XCTUnwrap(popUps(in: host).first { $0.titleOfSelectedItem == title }, "\(popUps(in: host).map { $0.titleOfSelectedItem ?? "nil" })")
            XCTAssertGreaterThanOrEqual(popUp.frame.width + 0.5, popUp.intrinsicContentSize.width, "\(title) is cut")
        }
    }

    private func popUps(in view: NSView) -> [NSPopUpButton] {
        view.subviews.flatMap { subview in (subview as? NSPopUpButton).map { [$0] } ?? popUps(in: subview) }
    }
}
