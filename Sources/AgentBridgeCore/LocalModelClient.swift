import Foundation

public struct LocalModelUsage: Equatable, Sendable {
    /// Provider-reported token values are kept separate from byte estimates.
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let estimatedInputTokens: Int

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, estimatedInputTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.estimatedInputTokens = estimatedInputTokens
    }
}

public struct LocalModelResponse: Equatable, Sendable {
    public let text: String
    public let usage: LocalModelUsage

    public init(text: String, usage: LocalModelUsage) {
        self.text = text
        self.usage = usage
    }
}

/// Direct HTTP access to an explicitly selected loopback model server.
/// Requests never use provider CLIs, credentials, URL caches, cookies, or
/// redirects. The server must still report the chosen model as local.
public final class LocalModelClient: @unchecked Sendable {
    public static let maximumResponseBytes = 2 * 1_024 * 1_024
    public static let requestTimeout: TimeInterval = 300
    public static let defaultDailyRunLimit = 200
    public static let defaultSessionRunLimit = 50

    private let sessionFactory: @Sendable () -> URLSession

    public init() {
        self.sessionFactory = { Self.makeSession() }
    }

    /// Validates persisted endpoint/settings structure without making a network request.
    public static func validateSettings(_ settings: LocalModelSettings) throws {
        try settings.validate()
        _ = try endpointURL(settings: settings, suffix: settings.backend == .ollama ? "/api/tags" : "/v1/models")
    }

    init(sessionFactory: @escaping @Sendable () -> URLSession) {
        self.sessionFactory = sessionFactory
    }

    public func models(settings: LocalModelSettings) async throws -> [LocalModelDescriptor] {
        try settings.validate()
        let endpoint = try Self.endpointURL(settings: settings, suffix: settings.backend == .ollama ? "/api/tags" : "/v1/models")
        var request = URLRequest(url: endpoint, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let session = sessionFactory()
        defer { session.invalidateAndCancel() }

        do {
            let data = try await withTaskCancellationHandler {
                try await Self.readModelList(request: request, session: session)
            } onCancel: {
                session.invalidateAndCancel()
            }
            return try Self.parseModels(data, backend: settings.backend)
        } catch is CancellationError {
            throw AgentBridgeError.processCancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AgentBridgeError.processCancelled
        } catch let error as AgentBridgeError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw AgentBridgeError.processTimedOut
        } catch {
            throw AgentBridgeError.providerFailed(.local, "Could not reach the configured local model endpoint: \(OutputRedactor.redact(error.localizedDescription))")
        }
    }

    public func testConnection(settings: LocalModelSettings) async throws -> Bool {
        _ = try await models(settings: settings)
        return true
    }

    public func generate(
        settings: LocalModelSettings,
        prompt: String,
        images: [ChatImagePayload] = [],
        cancellationRequestURL: URL?,
        cancellation: CancellationFlag = CancellationFlag(),
        maximumOutputBytes: Int = LocalModelClient.maximumResponseBytes,
        timeout: TimeInterval = LocalModelClient.requestTimeout,
        redactResponse: Bool = true,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> LocalModelResponse {
        try settings.validate()
        guard (1...Self.maximumResponseBytes).contains(maximumOutputBytes) else {
            throw AgentBridgeError.invalidInput("The local model reply size limit is invalid.")
        }
        guard !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentBridgeError.invalidInput("Select a local model first.")
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= Self.maximumResponseBytes else {
            throw AgentBridgeError.invalidInput("The local model prompt must not be empty and can be at most 2 MiB.")
        }
        try Self.requireLocalModelName(settings.model)
        try ChatImagePayload.validateCount(images.count)

        let request = try Self.chatRequest(settings: settings, prompt: prompt, images: images)
        let session = sessionFactory()
        defer { session.invalidateAndCancel() }
        let estimatedInputTokens = max(1, (prompt.utf8.count + 1) / 2)
        let deadline = Date().addingTimeInterval(min(max(timeout, 0.5), Self.requestTimeout))
        do {
            return try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: LocalModelResponse.self) { group in
                    group.addTask {
                        let listURL = try Self.endpointURL(
                            settings: settings,
                            suffix: settings.backend == .ollama ? "/api/tags" : "/v1/models"
                        )
                        var listRequest = URLRequest(url: listURL, timeoutInterval: Self.requestTimeout)
                        listRequest.httpMethod = "GET"
                        listRequest.setValue("application/json", forHTTPHeaderField: "Accept")
                        let data = try await Self.readModelList(request: listRequest, session: session)
                        let availableModels = try Self.parseModels(data, backend: settings.backend)
                        guard let selectedModel = availableModels.first(where: { $0.id == settings.model || $0.name == settings.model }) else {
                            throw AgentBridgeError.invalidInput("The selected local model is not in the model list reported by the server.")
                        }
                        try Self.requireLocalModelName(selectedModel.id)
                        try Self.requireLocalModelName(selectedModel.name)
                        if let reportedContextWindow = selectedModel.contextWindowTokens,
                           settings.contextWindowTokens > reportedContextWindow {
                            throw AgentBridgeError.invalidInput(
                                "The selected model reports a context window of \(reportedContextWindow) tokens, below the currently configured \(settings.contextWindowTokens) tokens; lower the local model context setting and try again."
                            )
                        }
                        if settings.backend == .openAICompatible {
                            // Both llama.cpp /props and LM Studio's REST API are
                            // optional. Use whichever capabilities the local
                            // server exposes before submitting chat.
                            let info = try await Self.openAICompatibleContextInfo(
                                settings: settings,
                                session: session,
                                includesLegacyAPI: false
                            )
                            try Self.requireContextFits(settings: settings, info: info)
                            try Self.requireReasoningEffortSupported(settings: settings, info: info)
                        }
                        if !images.isEmpty {
                            try await Self.requireVisionSupport(settings: settings, session: session)
                        }
                        return try await Self.readStream(
                            request: request,
                            session: session,
                            backend: settings.backend,
                            estimatedInputTokens: estimatedInputTokens,
                            maximumOutputBytes: maximumOutputBytes,
                            redactResponse: redactResponse,
                            onProgress: onProgress
                        )
                    }
                    group.addTask {
                        try await Self.pollCancellation(
                            cancellation: cancellation,
                            cancellationRequestURL: cancellationRequestURL,
                            deadline: deadline
                        )
                    }
                    defer {
                        group.cancelAll()
                        session.invalidateAndCancel()
                    }
                    guard let result = try await group.next() else {
                        throw AgentBridgeError.providerFailed(.local, "The local model returned no result.")
                    }
                    return result
                }
            } onCancel: {
                cancellation.cancel()
                session.invalidateAndCancel()
            }
        } catch is CancellationError {
            throw AgentBridgeError.processCancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AgentBridgeError.processCancelled
        } catch let error as AgentBridgeError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw AgentBridgeError.processTimedOut
        } catch {
            throw AgentBridgeError.providerFailed(.local, "Local model connection failed: \(OutputRedactor.redact(error.localizedDescription))")
        }
    }

    /// Asks the server how much context the selected model supports and, where
    /// it reports one, the context it is loaded with. Ollama answers through
    /// `/api/show` and `/api/ps`; OpenAI-compatible servers may report llama.cpp
    /// `/props` or LM Studio REST API details. Unsupported introspection is optional.
    /// This only reads; it never loads or downloads a model.
    public func contextInfo(settings: LocalModelSettings) async throws -> LocalModelContextInfo {
        try settings.validate()
        guard !settings.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentBridgeError.invalidInput("Select a local model first.")
        }
        try Self.requireLocalModelName(settings.model)
        let session = sessionFactory()
        defer { session.invalidateAndCancel() }
        do {
            return try await withTaskCancellationHandler {
                switch settings.backend {
                case .ollama:
                    return try await Self.ollamaContextInfo(settings: settings, session: session)
                case .openAICompatible:
                    return try await Self.openAICompatibleContextInfo(settings: settings, session: session)
                }
            } onCancel: {
                session.invalidateAndCancel()
            }
        } catch is CancellationError {
            throw AgentBridgeError.processCancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AgentBridgeError.processCancelled
        } catch let error as AgentBridgeError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw AgentBridgeError.processTimedOut
        } catch {
            throw AgentBridgeError.providerFailed(.local, "Could not reach the configured local model endpoint: \(OutputRedactor.redact(error.localizedDescription))")
        }
    }

    /// Refuses a request whose configured context the server cannot honor.
    /// Only an OpenAI-compatible server is checked: it ignores a requested
    /// context, so what it loaded is what the model gets. Ollama applies the
    /// `num_ctx` sent with each request.
    static func requireContextFits(settings: LocalModelSettings, info: LocalModelContextInfo) throws {
        guard settings.backend == .openAICompatible else { return }
        if let loaded = info.loadedTokens, settings.contextWindowTokens > loaded {
            throw AgentBridgeError.invalidInput(
                "The local server loaded the model with a context length of \(loaded) tokens, below the configured \(settings.contextWindowTokens) tokens. Lower the Local context window to \(loaded) tokens or less, or reload the model with a longer context length."
            )
        }
        if info.loadedTokens == nil, let maximum = info.modelMaximumTokens, settings.contextWindowTokens > maximum {
            throw AgentBridgeError.invalidInput(
                "The selected model supports at most \(maximum) tokens of context, below the configured \(settings.contextWindowTokens) tokens; lower the Local context window and try again."
            )
        }
    }

    static func requireReasoningEffortSupported(settings: LocalModelSettings, info: LocalModelContextInfo) throws {
        guard settings.backend == .openAICompatible,
              let selected = settings.reasoningEffort,
              let choices = info.reasoningEffortChoices,
              !choices.contains(selected) else { return }
        let levels = choices.filter { $0 != LocalModelSettings.reasoningEffortOff }
        guard !levels.isEmpty else {
            throw AgentBridgeError.invalidInput("The local server reports no reasoning effort levels for this model. Choose Server default, or none to turn thinking off.")
        }
        throw AgentBridgeError.invalidInput(
            "The selected reasoning effort is not supported by the local server's chat template. Choose Server default, none to turn thinking off, or a server-reported level: \(levels.joined(separator: ", "))."
        )
    }

    private static func ollamaContextInfo(settings: LocalModelSettings, session: URLSession) async throws -> LocalModelContextInfo {
        let showURL = try endpointURL(settings: settings, suffix: "/api/show")
        var showRequest = URLRequest(url: showURL, timeoutInterval: requestTimeout)
        showRequest.httpMethod = "POST"
        showRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        showRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        showRequest.httpBody = try JSONSerialization.data(withJSONObject: ["model": settings.model], options: [.sortedKeys])
        let showData = try await readModelList(request: showRequest, session: session)
        guard let show = try? JSONSerialization.jsonObject(with: showData) as? [String: Any], show["error"] == nil else {
            throw AgentBridgeError.providerFailed(.local, "The Ollama model details format is invalid.")
        }
        guard !containsRemoteMetadata(show) else {
            throw AgentBridgeError.providerFailed(.local, "Ollama reported that the model runs remotely or in the cloud; local mode stopped the reply.")
        }
        let maximum = (show["model_info"] as? [String: Any]).flatMap(ollamaContextLength(modelInfo:))

        // What a running model was loaded with. Not every Ollama reports it, and
        // a model that is not running has none, so a failure here is not an error.
        var loaded: Int?
        var isLoaded: Bool?
        if let psURL = try? endpointURL(settings: settings, suffix: "/api/ps") {
            var psRequest = URLRequest(url: psURL, timeoutInterval: requestTimeout)
            psRequest.httpMethod = "GET"
            psRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            if let data = try? await readModelList(request: psRequest, session: session),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let running = object["models"] as? [[String: Any]] {
                let match = running.first { ($0["name"] as? String) == settings.model || ($0["model"] as? String) == settings.model }
                isLoaded = match != nil
                loaded = match.flatMap { contextTokens($0["context_length"]) }
            }
        }
        return LocalModelContextInfo(modelMaximumTokens: maximum, loadedTokens: loaded, isLoaded: isLoaded)
    }

    /// The model's trained context from `/api/show`'s `model_info`, whose key is
    /// prefixed with the architecture, such as `llama.context_length`.
    static func ollamaContextLength(modelInfo: [String: Any]) -> Int? {
        if let architecture = modelInfo["general.architecture"] as? String,
           let value = contextTokens(modelInfo["\(architecture).context_length"]) {
            return value
        }
        return modelInfo.keys.sorted()
            .filter { $0.hasSuffix(".context_length") }
            .lazy
            .compactMap { contextTokens(modelInfo[$0]) }
            .first
    }

    /// LM Studio's REST API: `/api/v1/models` (0.4 and later) gives the model's
    /// maximum and the context of each loaded instance; `/api/v0/models/{id}`
    /// (0.3.6 and later) gives the maximum and whether it is loaded.
    ///
    /// A run asks only the newer API, the one that reports the loaded context,
    /// so a server without it costs one extra request per run, not two.
    private static func lmStudioContextInfo(
        settings: LocalModelSettings,
        session: URLSession,
        includesLegacyAPI: Bool = true
    ) async -> LocalModelContextInfo {
        if let url = try? endpointURL(settings: settings, suffix: "/api/v1/models", native: true),
           let data = try? await readModelList(request: getRequest(url), session: session),
           let info = parseLMStudioV1(data, model: settings.model) {
            return info
        }
        guard includesLegacyAPI else {
            return LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: nil, isLoaded: nil)
        }
        let encoded = settings.model.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
        if !encoded.isEmpty,
           let url = try? endpointURL(settings: settings, suffix: "/api/v0/models", native: true),
           let modelURL = URL(string: url.absoluteString + "/" + encoded),
           let data = try? await readModelList(request: getRequest(modelURL), session: session),
           let info = parseLMStudioV0(data, model: settings.model) {
            return info
        }
        return LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: nil, isLoaded: nil)
    }

    private static func openAICompatibleContextInfo(
        settings: LocalModelSettings,
        session: URLSession,
        includesLegacyAPI: Bool = true
    ) async throws -> LocalModelContextInfo {
        async let propsTask = llamaCppContextInfo(settings: settings, session: session)
        async let studioTask = lmStudioContextInfo(
            settings: settings,
            session: session,
            includesLegacyAPI: includesLegacyAPI
        )
        let (props, studio) = try await (propsTask, studioTask)
        if Task.isCancelled { throw CancellationError() }
        return LocalModelContextInfo(
            modelMaximumTokens: studio.modelMaximumTokens,
            loadedTokens: props.loadedTokens ?? studio.loadedTokens,
            isLoaded: props.isLoaded ?? studio.isLoaded,
            reasoningEffortLevels: props.reasoningEffortLevels
        )
    }

    /// llama.cpp exposes its active context size and chat-template reasoning
    /// levels from the loopback `/props` endpoint. Other OpenAI-compatible
    /// servers commonly return 404 or a different response, so this is optional.
    private static func llamaCppContextInfo(settings: LocalModelSettings, session: URLSession) async throws -> LocalModelContextInfo {
        guard let url = try? endpointURL(settings: settings, suffix: "/props", native: true) else {
            return LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: nil, isLoaded: nil)
        }
        do {
            let data = try await readModelList(request: getRequest(url), session: session)
            return parseLlamaCppProps(data)
                ?? LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: nil, isLoaded: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            return LocalModelContextInfo(modelMaximumTokens: nil, loadedTokens: nil, isLoaded: nil)
        }
    }

    static func parseLlamaCppProps(_ data: Data) -> LocalModelContextInfo? {
        guard data.count <= maximumResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let generation = object["default_generation_settings"] as? [String: Any]
        let loaded = contextTokens(generation?["n_ctx"])
        let caps = object["chat_template_caps"] as? [String: Any]
        let levels: [String]?
        if let rawLevels = caps?["reasoning_effort_levels"] as? [Any] {
            var seen = Set<String>()
            let parsedLevels = Array(rawLevels.prefix(64).compactMap { value -> String? in
                guard let value = value as? String,
                      LocalModelSettings.isValidReasoningEffort(value),
                      seen.insert(value).inserted else { return nil }
                return value
            })
            if rawLevels.isEmpty {
                levels = []
            } else if parsedLevels.isEmpty {
                levels = nil
            } else {
                levels = parsedLevels
            }
        } else {
            levels = nil
        }
        guard loaded != nil || levels != nil else { return nil }
        return LocalModelContextInfo(
            modelMaximumTokens: nil,
            loadedTokens: loaded,
            isLoaded: loaded == nil ? nil : true,
            reasoningEffortLevels: levels
        )
    }

    private static func getRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func parseLMStudioV1(_ data: Data, model: String) -> LocalModelContextInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = object["models"] as? [[String: Any]] else { return nil }
        func instances(_ item: [String: Any]) -> [[String: Any]] { item["loaded_instances"] as? [[String: Any]] ?? [] }
        guard let item = models.first(where: { item in
            (item["key"] as? String) == model
                || instances(item).contains { ($0["id"] as? String) == model }
                || (item["variants"] as? [String] ?? []).contains(model)
        }) else { return nil }
        let loadedInstances = instances(item)
        // An instance named exactly like the model wins; otherwise take the first.
        let instance = loadedInstances.first { ($0["id"] as? String) == model } ?? loadedInstances.first
        let loaded = instance.flatMap { ($0["config"] as? [String: Any]).flatMap { contextTokens($0["context_length"]) } }
        return LocalModelContextInfo(
            modelMaximumTokens: contextTokens(item["max_context_length"]),
            loadedTokens: loaded,
            isLoaded: !loadedInstances.isEmpty
        )
    }

    static func parseLMStudioV0(_ data: Data, model: String) -> LocalModelContextInfo? {
        guard let item = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (item["id"] as? String) == model else { return nil }
        let state = (item["state"] as? String)?.lowercased()
        return LocalModelContextInfo(
            modelMaximumTokens: contextTokens(item["max_context_length"]),
            loadedTokens: nil,
            isLoaded: state.map { $0 == "loaded" }
        )
    }

    private static func contextTokens(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, !(value is Bool) else { return nil }
        let tokens = number.intValue
        return (1...10_000_000).contains(tokens) ? tokens : nil
    }

    private static func readStream(
        request: URLRequest,
        session: URLSession,
        backend: LocalModelBackend,
        estimatedInputTokens: Int,
        maximumOutputBytes: Int,
        redactResponse: Bool,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws -> LocalModelResponse {
        let (bytes, response) = try await session.bytes(for: request, delegate: LocalModelNoRedirectDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw AgentBridgeError.providerFailed(.local, "The local model server response format is invalid.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw httpError(statusCode: http.statusCode)
        }

        var line: [UInt8] = []
        var totalBytes = 0
        var outputBytes = 0
        var output = ""
        var inputTokens: Int?
        var outputTokens: Int?
        var completed = false
        var openAIFinishReasonAccepted = false
        var lastProgressAt = Date.distantPast

        func consumeLine(_ line: [UInt8]) throws {
            guard !line.isEmpty else { return }
            let lineBytes = line.last == 0x0D ? Array(line.dropLast()) : line
            let data = Data(lineBytes)
            guard let text = String(data: data, encoding: .utf8) else {
                throw AgentBridgeError.providerFailed(.local, "The local model stream contains invalid UTF-8.")
            }
            switch backend {
            case .ollama:
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AgentBridgeError.providerFailed(.local, "The Ollama stream contains invalid JSON.")
                }
                guard !containsRemoteMetadata(object) else {
                    throw AgentBridgeError.providerFailed(.local, "Ollama reported that the model runs remotely or in the cloud; local mode stopped the reply.")
                }
                if let message = object["message"] as? [String: Any], let chunk = message["content"] as? String {
                    try append(chunk, to: &output, bytes: &outputBytes, maximumBytes: maximumOutputBytes)
                    emitProgressIfNeeded(onProgress, lastEmittedAt: &lastProgressAt)
                }
                if let count = object["prompt_eval_count"] as? Int, count >= 0 { inputTokens = count }
                if let count = object["eval_count"] as? Int, count >= 0 { outputTokens = count }
                if object["error"] != nil {
                    throw AgentBridgeError.providerFailed(.local, "Ollama reported a model execution error; the partial reply was not accepted.")
                }
                if let message = object["message"] as? [String: Any],
                   message["tool_calls"] != nil || message["function_call"] != nil {
                    throw AgentBridgeError.providerFailed(.local, "The local model requested a tool call; local chat currently accepts only plain-text replies.")
                }
                if object["done"] as? Bool == true {
                    if let reason = object["done_reason"] as? String,
                       !["stop", "eos_token", "end_turn"].contains(reason.lowercased()) {
                        throw AgentBridgeError.providerFailed(.local, "The Ollama reply did not complete normally; incomplete content will not be saved.")
                    }
                    completed = true
                }
            case .openAICompatible:
                guard text.hasPrefix("data:") else { return }
                let payload = text.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" {
                    guard openAIFinishReasonAccepted else {
                        throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream ended before providing a normal finish reason.")
                    }
                    completed = true
                    return
                }
                guard let payloadData = payload.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
                    throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream contains invalid JSON.")
                }
                if object["error"] != nil {
                    throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible server reported a model execution error; the partial reply was not accepted.")
                }
                if let usage = object["usage"] as? [String: Any] {
                    if let count = usage["prompt_tokens"] as? Int, count >= 0 { inputTokens = count }
                    if let count = usage["completion_tokens"] as? Int, count >= 0 { outputTokens = count }
                }
                guard let choices = object["choices"] as? [[String: Any]] else {
                    if object["usage"] != nil { return }
                    throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream is missing the choices array.")
                }
                if choices.isEmpty {
                    guard object["usage"] != nil else {
                        throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream has no candidate reply.")
                    }
                    return
                }
                guard choices.count == 1, let choice = choices.first,
                      (choice["index"] as? Int ?? 0) == 0 else {
                    throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream returned multiple or unknown candidate replies; local mode cannot decide safely.")
                }
                if choice["error"] != nil {
                    throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible stream reported a candidate reply error.")
                }
                let delta = choice["delta"] as? [String: Any]
                let message = choice["message"] as? [String: Any]
                if delta?["tool_calls"] != nil || delta?["function_call"] != nil
                    || message?["tool_calls"] != nil || message?["function_call"] != nil {
                    throw AgentBridgeError.providerFailed(.local, "The local model requested a tool call; local chat currently accepts only plain-text replies.")
                }
                if let finishReason = choice["finish_reason"] as? String {
                    guard ["stop", "eos_token", "end_turn"].contains(finishReason.lowercased()) else {
                        throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible reply did not complete normally; incomplete content will not be saved.")
                    }
                    openAIFinishReasonAccepted = true
                }
                if let delta, let chunk = delta["content"] as? String {
                    try append(chunk, to: &output, bytes: &outputBytes, maximumBytes: maximumOutputBytes)
                    emitProgressIfNeeded(onProgress, lastEmittedAt: &lastProgressAt)
                }
                if let message, let chunk = message["content"] as? String {
                    try append(chunk, to: &output, bytes: &outputBytes, maximumBytes: maximumOutputBytes)
                }
            }
        }

        for try await byte in bytes {
            totalBytes += 1
            guard totalBytes <= maximumResponseBytes else {
                throw AgentBridgeError.providerFailed(.local, "The local model response exceeds the 2 MiB limit.")
            }
            if byte == 0x0A {
                try consumeLine(line)
                line.removeAll(keepingCapacity: true)
                if completed { break }
            } else {
                guard line.count < 1_048_576 else {
                    throw AgentBridgeError.providerFailed(.local, "A local model stream line exceeds the 1 MiB limit.")
                }
                line.append(byte)
            }
        }
        if !completed, !line.isEmpty {
            try consumeLine(line)
        }
        guard completed else {
            throw AgentBridgeError.providerFailed(.local, "The local model stream ended early without a completion marker; an incomplete reply will not be accepted.")
        }
        guard !output.isEmpty else {
            throw AgentBridgeError.providerFailed(.local, "The local model finished streaming without reply text.")
        }
        onProgress?("The local model finished replying.")
        return LocalModelResponse(
            text: redactResponse ? OutputRedactor.redact(output) : output,
            usage: LocalModelUsage(inputTokens: inputTokens, outputTokens: outputTokens, estimatedInputTokens: estimatedInputTokens)
        )
    }

    private static func readModelList(request: URLRequest, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request, delegate: LocalModelNoRedirectDelegate())
        guard let http = response as? HTTPURLResponse else {
            throw AgentBridgeError.providerFailed(.local, "The local model server response format is invalid.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw httpError(statusCode: http.statusCode)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 1_048_576 else {
                throw AgentBridgeError.providerFailed(.local, "The local model list exceeds the 1 MiB limit.")
            }
            data.append(byte)
        }
        return data
    }

    private static func append(
        _ chunk: String,
        to output: inout String,
        bytes: inout Int,
        maximumBytes: Int
    ) throws {
        let count = chunk.utf8.count
        guard count <= maximumBytes - bytes else {
            throw AgentBridgeError.providerFailed(.local, "The local model text response exceeds the configured size limit; an incomplete reply was not accepted.")
        }
        output += chunk
        bytes += count
    }

    private static func emitProgressIfNeeded(
        _ callback: (@Sendable (String) -> Void)?,
        lastEmittedAt: inout Date
    ) {
        guard let callback, Date().timeIntervalSince(lastEmittedAt) >= 1 else { return }
        lastEmittedAt = Date()
        callback("The local model is writing a reply.")
    }

    private static func pollCancellation(
        cancellation: CancellationFlag,
        cancellationRequestURL: URL?,
        deadline: Date
    ) async throws -> LocalModelResponse {
        while !Task.isCancelled {
            if cancellation.isCancelled {
                throw AgentBridgeError.processCancelled
            }
            if let cancellationRequestURL, FileManager.default.fileExists(atPath: cancellationRequestURL.path) {
                try? FileManager.default.removeItem(at: cancellationRequestURL)
                throw AgentBridgeError.processCancelled
            }
            guard Date() < deadline else { throw AgentBridgeError.processTimedOut }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw CancellationError()
    }

    /// Ollama's `keep_alive` for these minutes: a duration such as "30m", -1 to
    /// keep the model loaded until Ollama stops, or nil to send nothing and
    /// leave Ollama's default.
    static func ollamaKeepAlive(_ minutes: Int?) -> Any? {
        guard let minutes, LocalModelSettings.isValidKeepAlive(minutes) else { return nil }
        return minutes == LocalModelSettings.keepLoadedUntilStopped ? -1 : "\(minutes)m"
    }

    /// Refuses to send images to a model the server says cannot read them, so
    /// they are never dropped without a word. Ollama lists `vision` in
    /// `/api/show`'s `capabilities`; LM Studio reports `vlm` as the model type.
    /// A server that reports neither is given the benefit of the doubt.
    private static func requireVisionSupport(settings: LocalModelSettings, session: URLSession) async throws {
        let supports: Bool?
        switch settings.backend {
        case .ollama:
            let showURL = try endpointURL(settings: settings, suffix: "/api/show")
            var showRequest = URLRequest(url: showURL, timeoutInterval: requestTimeout)
            showRequest.httpMethod = "POST"
            showRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            showRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            showRequest.httpBody = try JSONSerialization.data(withJSONObject: ["model": settings.model], options: [.sortedKeys])
            let data = try? await readModelList(request: showRequest, session: session)
            supports = data.flatMap(ollamaSupportsVision)
        case .openAICompatible:
            var result: Bool?
            if let url = try? endpointURL(settings: settings, suffix: "/api/v1/models", native: true),
               let data = try? await readModelList(request: getRequest(url), session: session) {
                result = lmStudioSupportsVision(data, model: settings.model)
            }
            supports = result
        }
        if supports == false {
            throw AgentBridgeError.invalidInput(
                "The selected local model cannot read images. Choose a vision model (for example qwen2.5vl, gemma3 or llava), or send the message without images."
            )
        }
    }

    static func ollamaSupportsVision(_ data: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let capabilities = object["capabilities"] as? [String] else { return nil }
        return capabilities.contains("vision")
    }

    static func lmStudioSupportsVision(_ data: Data, model: String) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = (object["models"] ?? object["data"]) as? [[String: Any]],
              let match = models.first(where: {
                  ($0["key"] as? String) == model || ($0["id"] as? String) == model
              }) else { return nil }
        if let capabilities = match["capabilities"] as? [String: Any], let vision = capabilities["vision"] as? Bool {
            return vision
        }
        if let type = match["type"] as? String {
            return type == "vlm"
        }
        return nil
    }

    static func chatRequest(settings: LocalModelSettings, prompt: String, images: [ChatImagePayload] = []) throws -> URLRequest {
        let url = try endpointURL(
            settings: settings,
            suffix: settings.backend == .ollama ? "/api/chat" : "/v1/chat/completions"
        )
        var request = URLRequest(url: url, timeoutInterval: requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var body: [String: Any]
        switch settings.backend {
        case .ollama:
            var message: [String: Any] = ["role": "user", "content": prompt]
            if !images.isEmpty {
                message["images"] = images.map(\.base64)
            }
            body = [
                "model": settings.model,
                "messages": [message],
                "stream": true,
                "options": ["num_ctx": settings.contextWindowTokens, "num_predict": settings.maxOutputTokens]
            ]
            if let keepAlive = ollamaKeepAlive(settings.keepAliveMinutes) {
                body["keep_alive"] = keepAlive
            }
        case .openAICompatible:
            let content: Any = images.isEmpty
                ? prompt
                : [["type": "text", "text": prompt]] + images.map {
                    ["type": "image_url", "image_url": ["url": $0.dataURL]] as [String: Any]
                }
            body = [
                "model": settings.model,
                "messages": [["role": "user", "content": content]],
                "stream": true,
                "max_tokens": settings.maxOutputTokens
            ]
            if let reasoningEffort = settings.reasoningEffort {
                body["reasoning_effort"] = reasoningEffort
            }
        }
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            throw AgentBridgeError.invalidInput("Could not encode the local model request.")
        }
        return request
    }

    /// `native` routes an OpenAI-compatible endpoint to the server's own REST
    /// API (LM Studio's `/api/v1/…`) beside the `/v1` root: a trailing `/v1` in
    /// the configured endpoint is dropped instead of kept.
    private static func endpointURL(settings: LocalModelSettings, suffix: String, native: Bool = false) throws -> URL {
        guard var components = URLComponents(string: settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "http",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let rawHost = components.host?.lowercased(),
              ["127.0.0.1", "::1"].contains(rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))),
              components.port.map({ (1...65_535).contains($0) }) ?? true else {
            throw AgentBridgeError.invalidInput("Local model endpoints must use http://127.0.0.1 or http://[::1] without credentials, query parameters, or fragments.")
        }
        let path = components.percentEncodedPath
        guard path.isEmpty || path == "/" || (
            path.hasPrefix("/") && !path.contains("%") && !path.contains("\\")
                && !path.contains("//")
                && path.split(separator: "/").allSatisfy { $0 != "." && $0 != ".." }
                && path.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~/").contains($0) }
        ) else {
            throw AgentBridgeError.invalidInput("The local model endpoint path contains unsafe or invalid characters.")
        }
        let prefix = path == "/" ? "" : path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var prefixSegments = prefix.split(separator: "/").map(String.init)
        var route = suffix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if settings.backend == .openAICompatible, native {
            while prefixSegments.last?.lowercased() == "v1" {
                prefixSegments.removeLast()
            }
        } else if settings.backend == .openAICompatible, route.hasPrefix("v1/") {
            // Keep one terminal /v1 whether the user entered a server root,
            // /v1, a trailing slash, or a custom prefix such as /proxy/v1.
            while prefixSegments.count > 1,
                  prefixSegments.suffix(2).map({ $0.lowercased() }) == ["v1", "v1"] {
                prefixSegments.removeLast()
            }
            if prefixSegments.last?.lowercased() == "v1" {
                route.removeFirst("v1/".count)
            }
        } else if settings.backend == .ollama, prefixSegments.last?.lowercased() == "api",
                  route.hasPrefix("api/") {
            route.removeFirst("api/".count)
        }
        let normalizedPrefix = prefixSegments.joined(separator: "/")
        components.path = "/" + ([normalizedPrefix, route]
            .filter { !$0.isEmpty }
            .joined(separator: "/"))
        components.percentEncodedPath = components.path
        guard let url = components.url else {
            throw AgentBridgeError.invalidInput("The local model endpoint format is invalid.")
        }
        return url
    }

    private static func parseModels(_ data: Data, backend: LocalModelBackend) throws -> [LocalModelDescriptor] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["error"] == nil else {
            throw AgentBridgeError.providerFailed(.local, "The local model list format is invalid.")
        }
        let records: [[String: Any]]
        switch backend {
        case .ollama:
            guard let values = object["models"] as? [[String: Any]] else {
                throw AgentBridgeError.providerFailed(.local, "The Ollama model list is missing the models array.")
            }
            records = values
        case .openAICompatible:
            guard let values = object["data"] as? [[String: Any]] else {
                throw AgentBridgeError.providerFailed(.local, "The OpenAI-compatible model list is missing the data array.")
            }
            records = values
        }
        guard records.count <= 2_048 else {
            throw AgentBridgeError.providerFailed(.local, "The local model list exceeds 2048 items.")
        }
        var result: [LocalModelDescriptor] = []
        var seen: Set<String> = []
        for item in records {
            guard !containsRemoteMetadata(item) else { continue }
            let id: String
            let name: String
            if backend == .ollama {
                id = item["model"] as? String ?? item["name"] as? String ?? ""
                name = item["name"] as? String ?? id
            } else {
                id = item["id"] as? String ?? ""
                name = item["name"] as? String ?? id
            }
            guard !id.isEmpty, id.utf8.count <= 256, !seen.contains(id),
                  !isRemoteModelTag(id), !isRemoteModelTag(name) else { continue }
            seen.insert(id)
            let context = findContextWindow(in: item)
            result.append(LocalModelDescriptor(id: id, name: name, contextWindowTokens: context))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func findContextWindow(in value: Any) -> Int? {
        guard let dictionary = value as? [String: Any] else { return nil }
        for key in ["context_length", "max_context_length", "context_window", "num_ctx", "contextWindowTokens"] {
            if let number = dictionary[key] as? NSNumber, number.intValue > 0, number.intValue <= 1_000_000 {
                return number.intValue
            }
        }
        for nested in dictionary.values {
            if let found = findContextWindow(in: nested) { return found }
        }
        return nil
    }

    private static func containsRemoteMetadata(_ value: Any) -> Bool {
        if let dictionary = value as? [String: Any] {
            for (key, nested) in dictionary {
                let lower = key.lowercased()
                if ["remote", "is_remote", "cloud", "hosted", "is_hosted"].contains(lower), isTruthyRemoteMarker(nested) {
                    return true
                }
                if lower.contains("remote_url") || lower.contains("cloud_url") || lower.contains("hosted_url") {
                    if nested is String, !(nested as? String ?? "").isEmpty { return true }
                }
                if ["remote_model", "remote_host", "cloud_model", "cloud_host", "hosted_model", "hosted_host"].contains(lower),
                   isTruthyRemoteMarker(nested) { return true }
                if containsRemoteMetadata(nested) { return true }
            }
        } else if let values = value as? [Any] {
            return values.contains(where: containsRemoteMetadata)
        }
        return false
    }

    private static func isTruthyRemoteMarker(_ value: Any) -> Bool {
        if let boolean = value as? Bool { return boolean }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String {
            let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalized.isEmpty && !["false", "0", "none", "null", "local", "localhost"].contains(normalized)
        }
        return false
    }

    private static func isRemoteModelTag(_ value: String) -> Bool {
        let normalized = value.lowercased()
        let components = normalized.split { !$0.isLetter && !$0.isNumber }
        return components.contains(where: { ["cloud", "hosted", "remote"].contains(String($0)) })
            || normalized.contains("ollama.com")
    }

    static func requireLocalModelName(_ value: String) throws {
        guard !isRemoteModelTag(value) else {
            throw AgentBridgeError.invalidInput("This model tag indicates a cloud, hosted or remote model; local mode refuses to use it.")
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.utf8.count <= 256,
              !value.contains("\0") else {
            throw AgentBridgeError.invalidInput("The local model name is invalid.")
        }
    }

    private static func httpError(statusCode: Int) -> AgentBridgeError {
        .providerFailed(.local, "The local model server returned HTTP \(statusCode); the error response body was not accepted.")
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = requestTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }
}

private final class LocalModelNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
