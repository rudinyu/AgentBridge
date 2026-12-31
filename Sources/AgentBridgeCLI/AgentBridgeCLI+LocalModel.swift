import Darwin
import Foundation
import AgentBridgeCore

extension AgentBridgeCLI {
    static func localModelCommand(_ arguments: [String], service: BridgeService) async throws {
        guard let action = arguments.first else {
            throw AgentBridgeError.invalidInput("Usage: agentbridge local settings|configure|models|test|context|preview discussion|project|helper|setup-check|pull …")
        }
        switch action {
        case "settings", "current":
            guard arguments.count == 1 else {
                throw AgentBridgeError.invalidInput("Usage: agentbridge local settings")
            }
            let bridgeSettings = try service.settings()
            let profile = try service.selectedAccountProfile(provider: .local)
            let local = bridgeSettings.localModel
            print("Mode: Local model (uses no API key or subscription usage)")
            print("Local account: \(profile.name) · \(profile.id.uuidString.lowercased())")
            print("Shared memory: \(profile.allowsSharedMemory ? "allowed" : "not allowed")")
            print("Backend: \(localBackendName(local.backend))")
            print("Endpoint: \(local.endpoint)")
            print("Model: \(local.model.isEmpty ? "not set" : local.model)")
            print("Context window: \(local.contextWindowTokens) tokens")
            print("Output reserve: \(local.maxOutputTokens) tokens")
            if local.backend == .openAICompatible {
                print("Reasoning effort: \(local.reasoningEffort ?? "server default (no override)")")
            } else if let effort = local.reasoningEffort {
                print("Reasoning effort: \(effort) (stored, not sent to Ollama)")
            }
            print("Keep loaded: \(localKeepAliveDescription(local))")
        case "configure":
            try await localModelConfigure(arguments, service: service)
        case "models":
            guard arguments.count == 1 else { throw AgentBridgeError.invalidInput("Usage: agentbridge local models") }
            let settings = try service.settings().localModel
            let models = try await service.localModels(settings: settings)
            if models.isEmpty {
                print("This endpoint has no available models: \(settings.endpoint)")
                print("Start Ollama or LM Studio yourself and prepare a model in that app first; AgentBridge does not download models or start services.")
                return
            }
            for model in models {
                let context = model.contextWindowTokens.map { " · context \($0)" } ?? ""
                print("\(model.id) · \(model.name)\(context)")
            }
        case "test":
            guard arguments.count == 1 else { throw AgentBridgeError.invalidInput("Usage: agentbridge local test") }
            let settings = try service.settings().localModel
            let ready = try await service.testLocalModelConnection(settings: settings)
            if ready {
                print("Local model connection succeeded: \(settings.model) · \(settings.endpoint)")
            } else {
                print("The local model is not ready: \(settings.endpoint). Make sure you started the local service and chose an available model.")
            }
        case "context":
            try await localModelContext(arguments, service: service)
        case "preview":
            try await localModelPreview(arguments, service: service)
        case "helper":
            try await localHelperCommand(arguments, service: service)
        case "setup-check":
            try await localSetupCheck(arguments, service: service)
        case "pull":
            try await localPull(arguments, service: service)
        default:
            throw AgentBridgeError.invalidInput("Unknown local subcommand \(action). Usage: agentbridge local settings|configure|models|test|context|preview|helper|setup-check|pull …")
        }
    }

    static func localBackendName(_ backend: LocalModelBackend) -> String {
        switch backend {
        case .ollama: "Ollama"
        case .openAICompatible: "OpenAI-compatible"
        }
    }

    static func printContextCompressionPreview(
        _ preview: ContextCompressionPreview,
        settings: LocalModelSettings,
        reportedLoadedContextTokens: Int? = nil
    ) {
        let report = preview.report
        let estimatedTokens = Int((Double(report.sentBytes) / 2.0).rounded(.up))
        let contextWindow = settings.backend == .openAICompatible
            ? min(settings.contextWindowTokens, reportedLoadedContextTokens ?? settings.contextWindowTokens)
            : settings.contextWindowTokens
        let byteBudget = max(0, contextWindow - settings.maxOutputTokens - 512)
        print("Local context preview")
        print("Bytes (original / to be sent): \(report.originalInputBytes) / \(report.sentBytes)")
        print("Input estimated from UTF-8 bytes: about \(estimatedTokens) tokens; this is not an exact tokenizer count.")
        print("Context compression byte cap: about \(byteBudget) UTF-8 bytes (\(settings.maxOutputTokens) reserved for output, plus a 512-token safety margin); this is conservative and not an exact tokenizer count.")
        if settings.backend == .openAICompatible, let reportedLoadedContextTokens {
            print("Preview context limit: the smaller of the configured \(settings.contextWindowTokens) and detected loaded \(reportedLoadedContextTokens) tokens.")
        }
        print("Turns: source \(report.originalTurnCount) · recent verbatim \(report.recentVerbatimCount) · omitted \(report.omittedTurnCount) · history excerpt sources \(report.excerptSourceIDs.count)")
        if report.refusalReason != nil {
            print("Needs adjusting before it can be sent: the full current prompt, pinned notes and protected history cannot safely fit the available budget. Shorten the prompt or notes, or raise the local model's context window; no request will be sent.")
        } else if preview.requiresReview {
            print("The context needs adjusting before it can be sent; edit the prompt or change the budget settings first.")
        } else {
            print(report.compressionApplied
                ? "Applied safe, readable context compression automatically."
                : "The full context was kept; no compression was needed.")
        }
        print("Preview digest (only for checking staleness, not an approval token): \(preview.previewDigest)")
        if let compressedPrompt = preview.compressedPrompt {
            print("\n--- Context to be sent ---\n\(compressedPrompt)\n--- End of context ---")
        } else {
            print("\nNo provider prompt was assembled; sending is blocked until the context can be represented safely.")
            for section in preview.sections {
                print("\n--- \(section.title) ---")
                if !section.sourceIDs.isEmpty { print("Sources: \(section.sourceIDs.joined(separator: ", "))") }
                print(section.text)
            }
            if preview.sections.isEmpty, let refusalReason = report.refusalReason {
                print("Protected context: \(refusalReason)")
            }
        }
    }

    static func localKeepAliveDescription(_ settings: LocalModelSettings) -> String {
        guard settings.backend == .ollama else { return "managed by the server" }
        switch settings.keepAliveMinutes {
        case nil: return "Ollama default (5 minutes)"
        case LocalModelSettings.keepLoadedUntilStopped?: return "until Ollama stops"
        case let minutes?: return "\(minutes) minutes after each request"
        }
    }

    static func localModelConfigure(_ arguments: [String], service: BridgeService) async throws {
        guard arguments.count > 1 else {
            throw AgentBridgeError.invalidInput("Usage: agentbridge local configure --backend ollama|openai-compatible --endpoint URL --model NAME [--context-window TOKENS] [--max-output TOKENS] [--reasoning-effort default|LEVEL] [--keep-alive MINUTES|forever|default]")
        }
        let bridgeSettings = try service.settings()
        var local = bridgeSettings.localModel
        var seen = Set<String>()
        var index = 1
        while index < arguments.count {
            let option = arguments[index]
            guard seen.insert(option).inserted else {
                throw AgentBridgeError.invalidInput("\(option) cannot be repeated.")
            }
            index += 1
            switch option {
            case "--backend":
                let value = try nextOptionValue(option, arguments: arguments, index: &index)
                switch value {
                case "ollama": local.backend = .ollama
                case "openai-compatible": local.backend = .openAICompatible
                default: throw AgentBridgeError.invalidInput("--backend must be ollama or openai-compatible.")
                }
            case "--endpoint":
                local.endpoint = try nextOptionValue(option, arguments: arguments, index: &index)
            case "--model":
                local.model = try nextOptionValue(option, arguments: arguments, index: &index)
            case "--context-window":
                let value = try nextOptionValue(option, arguments: arguments, index: &index)
                guard let parsed = Int(value), parsed > 0 else {
                    throw AgentBridgeError.invalidInput("--context-window must be a positive token count.")
                }
                local.contextWindowTokens = parsed
            case "--max-output":
                let value = try nextOptionValue(option, arguments: arguments, index: &index)
                guard let parsed = Int(value), parsed > 0 else {
                    throw AgentBridgeError.invalidInput("--max-output must be a positive token count.")
                }
                local.maxOutputTokens = parsed
            case "--reasoning-effort":
                let value = try nextOptionValue(option, arguments: arguments, index: &index)
                local.reasoningEffort = value == "default" ? nil : value
            case "--keep-alive":
                let value = try nextOptionValue(option, arguments: arguments, index: &index)
                switch value {
                case "default":
                    local.keepAliveMinutes = nil
                case "forever":
                    local.keepAliveMinutes = LocalModelSettings.keepLoadedUntilStopped
                default:
                    guard let parsed = Int(value), LocalModelSettings.keepAliveMinutesRange.contains(parsed) else {
                        throw AgentBridgeError.invalidInput("--keep-alive must be a number of minutes from 1 to 10080, forever, or default.")
                    }
                    local.keepAliveMinutes = parsed
                }
            case "--api-key", "--api-key-env":
                throw AgentBridgeError.invalidInput("Local models do not use API keys. This option is unsupported.")
            default:
                throw AgentBridgeError.invalidInput("Unknown local configure option \(option).")
            }
        }
        guard (1_024...131_072).contains(local.contextWindowTokens),
              (1...32_768).contains(local.maxOutputTokens),
              local.contextWindowTokens - local.maxOutputTokens > 512 else {
            throw AgentBridgeError.invalidInput("The context window must be 1,024–131,072 tokens, the output reserve must be 1–32,768 tokens, and at least 513 tokens must remain beyond the output reserve for input and a safety margin.")
        }
        if seen.contains("--reasoning-effort"), local.backend == .ollama, local.reasoningEffort != nil {
            throw AgentBridgeError.invalidInput("Reasoning effort is available only for OpenAI-compatible local endpoints; Ollama's native request has no equivalent.")
        }
        try service.updateSettings { $0.localModel = local }
        if local.backend == .openAICompatible, let effort = local.reasoningEffort {
            print("Reasoning effort \(effort) will be sent per request. Unless `agentbridge local context` reports it, support is unverified and the server may ignore or reject it.")
        }
        if local.keepAliveMinutes != nil, local.backend != .ollama {
            print("Note: the keep-loaded time is sent to Ollama only; OpenAI-compatible servers such as LM Studio manage it themselves.")
        }
        print("Saved the local model settings. AgentBridge never starts a service, downloads a model or switches to a cloud service on its own.")
        print("Run `agentbridge local test` to test the connection explicitly, or `agentbridge local models` to refresh the model list.")
    }

    /// Shows what the server reports about the selected model's context and the
    /// context window AgentBridge suggests; `--apply` saves that suggestion.
    static func localModelContext(_ arguments: [String], service: BridgeService) async throws {
        guard arguments.count == 1 || (arguments.count == 2 && arguments[1] == "--apply") else {
            throw AgentBridgeError.invalidInput("Usage: agentbridge local context [--apply]")
        }
        let settings = try service.settings().localModel
        let info = try await service.localModelContextInfo(settings: settings)
        print("Model: \(settings.model) · \(localBackendName(settings.backend))")
        print("Model maximum context: \(info.modelMaximumTokens.map { "\($0) tokens" } ?? "not reported")")
        switch (info.isLoaded, info.loadedTokens) {
        case (_, let loaded?): print("Loaded with context: \(loaded) tokens")
        case (true?, nil): print("Loaded; the server does not report its context length.")
        case (false?, nil): print("Not loaded now.")
        case (nil, nil): print("Loaded context: not reported")
        }
        print("Configured context window: \(settings.contextWindowTokens) tokens")
        if settings.backend == .openAICompatible {
            print("An OpenAI-compatible server keeps the context it loaded the model with; Local requests are refused when the configured window is larger.")
            if let levels = info.reasoningEffortLevels {
                print("Server-reported reasoning effort levels: \(levels.isEmpty ? "no levels" : levels.joined(separator: ", ")). `--reasoning-effort none` turns thinking off.")
            } else {
                print("Reasoning effort levels: not reported. Server default is safest; a manually selected level may be ignored or rejected.")
            }
        } else {
            print("Ollama uses the configured context window for each request (num_ctx).")
        }
        guard let suggestion = info.suggestedContextWindow(
            backend: settings.backend,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        ) else {
            print("The server reports no context length, so there is no suggestion. Set it yourself with `agentbridge local configure --context-window N`.")
            return
        }
        let updated = settings.applyingContextWindow(suggestion)
        print("Suggested context window: \(suggestion) tokens" + (updated.maxOutputTokens != settings.maxOutputTokens ? " (output reserve \(updated.maxOutputTokens) tokens)" : ""))
        guard arguments.count == 2 else {
            if suggestion != settings.contextWindowTokens { print("Run `agentbridge local context --apply` to save it.") }
            return
        }
        try updated.validate()
        try service.updateSettings { $0.localModel = updated }
        print("Saved the suggested context window.")
    }

    static func localModelPreview(_ arguments: [String], service: BridgeService) async throws {
        guard arguments.count == 3 else {
            throw AgentBridgeError.invalidInput("Usage: agentbridge local preview discussion CHAT-ID|project SESSION-ID < prompt.txt")
        }
        let target = arguments[1]
        guard let id = UUID(uuidString: arguments[2]) else {
            throw AgentBridgeError.invalidInput("The preview needs a valid chat or session UUID.")
        }
        let promptLimit = target == "project" ? 256 * 1_024 : DiscussionStore.maximumTextBytes
        let prompt = try readPromptFromStandardInput(maximumBytes: promptLimit)
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentBridgeError.invalidInput("The prompt cannot be empty.")
        }
        let settings = try service.settings().localModel
        let reportedLoadedContextTokens: Int?
        if settings.backend == .openAICompatible {
            reportedLoadedContextTokens = try? await service.localModelContextInfo(settings: settings).loadedTokens
        } else {
            reportedLoadedContextTokens = nil
        }
        let preview: ContextCompressionPreview
        switch target {
        case "discussion":
            preview = try service.previewDiscussionContext(
                id: id,
                currentPrompt: prompt,
                settings: settings,
                reportedLoadedContextTokens: reportedLoadedContextTokens
            )
        case "project":
            preview = try await service.previewProjectContext(
                sessionID: id,
                currentPrompt: prompt,
                settings: settings,
                reportedLoadedContextTokens: reportedLoadedContextTokens
            )
        default:
            throw AgentBridgeError.invalidInput("The preview target must be discussion or project.")
        }
        printContextCompressionPreview(preview, settings: settings, reportedLoadedContextTokens: reportedLoadedContextTokens)
    }
}
