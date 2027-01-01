import AgentBridgeCore
import SwiftUI

/// What the App shows for a Local model's reasoning effort. `info` is what the
/// last detection returned, or nil when the server has not been asked.
@MainActor
enum LocalReasoningEffortPresentation {
    static func choices(info: LocalModelContextInfo?) -> [String] {
        info?.reasoningEffortChoices ?? LocalModelSettings.commonReasoningEfforts
    }

    /// The level comes first, so a narrow picker cuts the remark and not the level.
    static func label(_ effort: String, info: LocalModelContextInfo?, model: AppModel) -> String {
        // `none` means the same before detection, when it is not among the choices.
        if effort == LocalModelSettings.reasoningEffortOff { return model.localized("none (thinking off)") }
        if choices(info: info).contains(effort) { return effort }
        return info?.reasoningEffortLevels == nil
            ? model.localizedFormat("%@ (custom level)", effort)
            : model.localizedFormat("%@ (not reported by the server)", effort)
    }

    static func note(info: LocalModelContextInfo?, model: AppModel) -> String {
        guard let info else {
            return model.localized("Detect context size also asks the server which reasoning levels it supports. Until then, Server default is safest; common choices are sent per request and may be ignored or rejected. A custom level is also unverified.")
        }
        return info.reasoningEffortLevels == nil
            ? model.localized("The local server did not report supported reasoning levels. Server default is safest; common choices are sent per request and may be ignored or rejected. A custom level is also unverified.")
            : model.localized("Reasoning choices come from the local server's reported chat-template capabilities. Server default sends no reasoning_effort field.")
    }
}

struct LocalModelSettingsSection: View {
    @Bindable var model: AppModel

    private var localSettings: LocalModelSettings { model.settings.localModel }

    private var reasoningEffortChoices: [String] {
        LocalReasoningEffortPresentation.choices(info: model.localModelContextInfo)
    }

    private func effortLabel(_ effort: String) -> String {
        LocalReasoningEffortPresentation.label(effort, info: model.localModelContextInfo, model: model)
    }

    var body: some View {
        GroupBox(model.localized("Local model settings")) {
            VStack(alignment: .leading, spacing: 9) {
                OllamaSetupSection(model: model)

                Picker(model.localized("Backend"), selection: $model.settings.localModel.backend) {
                    Text(model.localized("Ollama")).tag(LocalModelBackend.ollama)
                    Text(model.localized("OpenAI-compatible · LM Studio")).tag(LocalModelBackend.openAICompatible)
                }
                .pickerStyle(.menu)

                TextField(model.localized("Loopback endpoint"), text: $model.settings.localModel.endpoint)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityHint(model.localized("Use a numeric loopback address on this Mac."))

                TextField(model.localized("Model name"), text: $model.settings.localModel.model)
                    .textFieldStyle(.roundedBorder)

                if !model.localModelModels.isEmpty {
                    Picker(model.localized("Available models"), selection: $model.settings.localModel.model) {
                        ForEach(model.localModelModels) { descriptor in
                            Text(descriptor.name).tag(descriptor.id)
                        }
                    }
                    .pickerStyle(.menu)
                }

                HStack(spacing: 10) {
                    TextField(model.localized("Context window (tokens)"), value: $model.settings.localModel.contextWindowTokens, format: .number)
                        .textFieldStyle(.roundedBorder)
                    TextField(model.localized("Output reserve (tokens)"), value: $model.settings.localModel.maxOutputTokens, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
                .font(.caption)
                Text(model.localized("Context window: 1,024–131,072 tokens. Output reserve: 1–32,768 tokens, leaving at least 513 tokens for input and safety margin. Token estimates are approximate."))
                    .font(.caption2).foregroundStyle(.secondary)
                if localSettings.backend == .openAICompatible {
                    // The name goes above the picker, so the sidebar leaves the
                    // whole width to the selected level.
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.localized("Reasoning effort"))
                            .accessibilityHidden(true)
                        Picker(model.localized("Reasoning effort"), selection: $model.settings.localModel.reasoningEffort) {
                            Text(model.localized("Server default")).tag(Optional<String>.none)
                            ForEach(reasoningEffortChoices, id: \.self) { effort in
                                Text(effortLabel(effort)).tag(Optional(effort))
                            }
                            if let selected = localSettings.reasoningEffort,
                               !reasoningEffortChoices.contains(selected) {
                                Text(effortLabel(selected)).tag(Optional(selected))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                    }
                    if model.localModelContextInfo?.reasoningEffortLevels == nil {
                        TextField(model.localized("Custom level (unverified)"), text: Binding(
                            get: {
                                guard let selected = localSettings.reasoningEffort,
                                      !LocalModelSettings.commonReasoningEfforts.contains(selected) else { return "" }
                                return selected
                            },
                            set: { value in
                                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    if let selected = model.settings.localModel.reasoningEffort,
                                       !LocalModelSettings.commonReasoningEfforts.contains(selected) {
                                        model.settings.localModel.reasoningEffort = nil
                                    }
                                } else {
                                    model.settings.localModel.reasoningEffort = trimmed
                                }
                            }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityHint(model.localized("A custom effort value is sent without server capability validation and may be ignored or rejected."))
                    }
                    Text(LocalReasoningEffortPresentation.note(info: model.localModelContextInfo, model: model))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LocalContextDetectionView(model: model)
                if localSettings.backend == .ollama {
                    LocalKeepAlivePicker(model: model)
                }

                GroupBox(model.localized("Local run limits")) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let usage = model.usage.localModelUsageStatistics {
                            Text(model.localizedFormat(
                                "Runs in the last rolling 24 hours: %d of %d",
                                usage.localDailyRuns,
                                LocalModelClient.defaultDailyRunLimit
                            ))
                            if model.hasSelectedLocalRunScope {
                                Text(model.localizedFormat(
                                    "Runs in the selected local chat/session: %d of %d",
                                    usage.localSessionRuns,
                                    LocalModelClient.defaultSessionRunLimit
                                ))
                            } else {
                                Text(model.localized("Select a local chat or project session to view its session count."))
                            }
                        } else {
                            Text(model.localized("Local run counts are not available until a workspace is selected."))
                        }
                        Text(model.localized("These are fixed AgentBridge request ceilings. Each authorized request attempt counts; they are app limits, not provider quota or billing."))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Button(model.localized("Save local model settings")) { model.saveLocalModelSettings() }
                        .buttonStyle(.borderedProminent)
                    Button(model.localized("Refresh models")) { model.refreshLocalModels() }
                        .disabled(model.isRefreshingLocalModels || model.isTestingLocalModel)
                    Button(model.localized("Test connection")) { model.testLocalModelConnectionFromUI() }
                        .disabled(model.isRefreshingLocalModels || model.isTestingLocalModel)
                }
                .controlSize(.small)

                Text(model.localized(model.localModelStatus))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let error = model.localModelError {
                    Label(model.localized(error), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Label(model.localized("Only explicit actions contact the configured loopback service: Refresh models, Test connection, the guided setup's check, and helper requests. AgentBridge downloads a model or opens Ollama only when you click to, and never uses cloud fallback."), systemImage: "lock.shield")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                LocalHelperSettingsSection(model: model)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
        }
        .onChange(of: model.settings.localModel) { _, _ in
            model.localModelSettingsDidChange()
        }
    }
}

struct ContextPreviewSheet: View {
    @Bindable var model: AppModel
    let preview: ContextCompressionPreview
    let settings: LocalModelSettings?
    @Environment(\.dismiss) private var dismiss

    private var estimatedInputTokens: Int {
        Int((Double(preview.report.sentBytes) / 2.0).rounded(.up))
    }

    private var inputByteBudget: Int? {
        guard let settings else { return nil }
        let contextWindow = settings.backend == .openAICompatible
            ? min(settings.contextWindowTokens, model.detectedLocalLoadedContextTokens ?? settings.contextWindowTokens)
            : settings.contextWindowTokens
        return max(0, contextWindow - settings.maxOutputTokens - 512)
    }

    private var summaryLabel: String {
        if preview.requiresReview {
            return model.localized("No provider request was prepared because the context needs changes.")
        }
        if preview.report.compressionApplied {
            return model.localizedFormat(
                "Readable context: %d recent verbatim turns, %d excerpt sources, and %d omitted turns.",
                preview.report.recentVerbatimCount,
                preview.report.excerptSourceIDs.count,
                preview.report.omittedTurnCount
            )
        }
        return model.localizedFormat("Full context retained: %d turns remain verbatim.", preview.report.originalTurnCount)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.localized("Context preview"))
                        .font(.title2.weight(.semibold))
                    Text(summaryLabel)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.localized("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if preview.report.refusalReason != nil {
                        Label(model.localized("Context needs changes before sending"), systemImage: "exclamationmark.triangle.fill")
                            .font(.callout.weight(.semibold)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(model.localized(settings == nil
                            ? "Some protected context cannot fit safely. Shorten the current prompt or pinned memory notes, then retry; no request was sent."
                            : "Some protected context cannot fit safely. Shorten the current prompt or pinned memory notes, or increase the configured context window; no request was sent."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else if preview.report.compressionApplied {
                        Label(model.localized("Older context was compressed into readable excerpts; recent turns and the exact current request are preserved."), systemImage: "text.badge.plus")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Label(model.localized("No compression was needed. The current request remains unchanged."), systemImage: "checkmark.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }

                    HStack(spacing: 10) {
                        metric(model.localized("Bytes before"), value: String(preview.report.originalInputBytes))
                        metric(model.localized("Prepared input bytes"), value: String(preview.report.sentBytes))
                        metric(model.localized("Estimated input from bytes"), value: "≈ \(estimatedInputTokens) tokens")
                    }
                    if let settings, let inputByteBudget {
                        Text(model.localizedFormat("Context compression is capped at about %@ UTF-8 bytes after reserving %@ output tokens and a 512-token safety margin. Byte counts are a conservative planning limit, not an exact tokenizer count.", String(inputByteBudget), String(settings.maxOutputTokens)))
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if settings.backend == .openAICompatible,
                           let loaded = model.detectedLocalLoadedContextTokens {
                            Text(model.localizedFormat("This preview uses the detected loaded context of %@ tokens.", String(loaded)))
                                .font(.caption2).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(model.localized("The provider controls its context window and tokenizer. This byte-based input estimate is not an exact token count."))
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    GroupBox(model.localized("Context sources")) {
                        VStack(alignment: .leading, spacing: 5) {
                            sourceCount(model.localized("Historical turns"), count: preview.report.originalTurnCount)
                            sourceCount(model.localized("Recent verbatim turns"), count: preview.report.recentVerbatimCount)
                            sourceCount(model.localized("Historical excerpts"), count: preview.report.excerptSourceIDs.count)
                            sourceCount(model.localized("Omitted turns"), count: preview.report.omittedTurnCount)
                            if !preview.report.omittedTurnIDs.isEmpty {
                                Text(model.localizedFormat("Omitted turn IDs: %@", preview.report.omittedTurnIDs.joined(separator: ", ")))
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Text(model.localized("Readable context prepared for the request"))
                        .font(.headline)
                    if preview.sections.isEmpty {
                        Text(preview.compressedPrompt ?? model.localized("No provider prompt was composed."))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(preview.sections.enumerated()), id: \.offset) { _, section in
                            GroupBox(model.localized(section.title)) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(section.text.isEmpty ? model.localized("No text in this section.") : section.text)
                                        .font(.system(.caption, design: .monospaced))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if !section.sourceIDs.isEmpty {
                                        Text(model.localizedFormat("Sources: %@", section.sourceIDs.joined(separator: ", ")))
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.headline.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func sourceCount(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(String(count)).font(.caption.monospacedDigit())
        }
        .font(.caption)
    }
}

/// Reads the selected model's context from the local service and offers a
/// context window that fits it. Nothing is saved until the user saves.
struct LocalContextDetectionView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(model.localized("Detect context size")) { model.detectLocalModelContext() }
                    .disabled(model.isDetectingLocalContext || model.settings.localModel.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if model.isDetectingLocalContext { ProgressView().controlSize(.small) }
                if let suggestion = model.suggestedLocalContextWindow,
                   suggestion != model.settings.localModel.contextWindowTokens {
                    Button(model.localizedFormat("Use %@ tokens", String(suggestion))) {
                        model.applySuggestedLocalContextWindow()
                    }
                }
            }
            .controlSize(.small)
            if let info = model.localModelContextInfo {
                Text(model.localizedFormat(
                    "Model maximum: %@ · Loaded with: %@",
                    info.modelMaximumTokens.map(String.init) ?? model.localized("not reported"),
                    info.loadedTokens.map(String.init) ?? model.localized(info.isLoaded == false ? "not loaded" : "not reported")
                ))
                .font(.caption.monospacedDigit())
                if let levels = info.reasoningEffortLevels {
                    Text(model.localizedFormat("Server-reported reasoning effort levels: %@", levels.isEmpty ? model.localized("none") : levels.joined(separator: ", ")))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.settings.localModel.backend == .openAICompatible,
                   let loaded = info.loadedTokens,
                   model.settings.localModel.contextWindowTokens > loaded {
                    Text(model.localizedFormat("This Local server loaded the model with %@ tokens of context. Requests are refused if the configured window is larger; lower it, or reload the model with a longer context.", String(loaded)))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(model.localized(model.settings.localModel.backend == .ollama
                ? "Ollama uses this context window for every request. The suggestion is the model's maximum, held to what this Mac's memory can carry."
                : "OpenAI-compatible servers keep the context they loaded. A reported loaded value is used for the suggestion and context preview; reload the model with a longer context to increase it."))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// How long Ollama keeps the model loaded after each request. Saved with the
/// other Local model settings.
struct LocalKeepAlivePicker: View {
    @Bindable var model: AppModel

    private static let presets: [Int?] = [nil, 30, 60, 240, 1_440, LocalModelSettings.keepLoadedUntilStopped]

    private var choices: [Int?] {
        let current = model.settings.localModel.keepAliveMinutes
        return Self.presets.contains(current) ? Self.presets : Self.presets + [current]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(model.localized("Keep model loaded"), selection: $model.settings.localModel.keepAliveMinutes) {
                ForEach(choices, id: \.self) { minutes in
                    Text(label(minutes)).tag(minutes)
                }
            }
            .pickerStyle(.menu)
            Text(model.localized("A loaded model answers sooner and keeps its prompt cache, but holds its memory while idle. Sent to Ollama with each request."))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func label(_ minutes: Int?) -> String {
        switch minutes {
        case nil:
            return model.localized("Ollama default (5 minutes)")
        case LocalModelSettings.keepLoadedUntilStopped?:
            return model.localized("Until Ollama stops")
        case let minutes? where minutes % 60 == 0:
            return model.localizedFormat("%d hour(s) after each request", minutes / 60)
        case let minutes?:
            return model.localizedFormat("%d minute(s) after each request", minutes)
        }
    }
}
