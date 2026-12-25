import CoreFoundation
import Darwin
import Foundation

public enum ProviderOutputParser {
    public static func progressMessage(provider: AgentProvider, jsonLine: String) -> String? {
        guard let data = jsonLine.data(using: .utf8),
              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return nil }
        switch provider {
        case .codex:
            switch type {
            case "thread.started": return "Codex started working."
            case "turn.started": return "Codex is processing the request."
            case "item.started": return "Codex is inspecting the workspace."
            case "turn.completed": return "Codex completed the response."
            case "turn.failed", "error", "turn_error": return "Codex reported a run error."
            default: return nil
            }
        case .claude:
            switch type {
            case "system": return "Claude started the interaction."
            case "stream_event":
                guard let body = event["event"] as? [String: Any], let eventType = body["type"] as? String else { return nil }
                if eventType == "content_block_delta",
                   let delta = body["delta"] as? [String: Any], delta["type"] as? String == "text_delta" {
                    return "Claude is writing a response."
                }
                if eventType == "content_block_start",
                   let block = body["content_block"] as? [String: Any], block["type"] as? String == "tool_use" {
                    return "Claude is using a restricted tool."
                }
                return nil
            case "result": return "Claude completed the response."
            case "error": return "Claude reported a run error."
            default: return nil
            }
        case .local:
            return nil
        }
    }

    /// The provider's own reason for a failed run, such as a rejected model, so
    /// the user sees why instead of only an exit code. It is redacted and short;
    /// the error event the CLI wrote comes first, then its last error-output line.
    public static func failureDetail(provider: AgentProvider, standardOutput: Data, standardError: Data) -> String? {
        (lastReportedError(provider: provider, standardOutput: standardOutput) ?? lastErrorOutputLine(standardError))
            .flatMap(sanitizedDetail)
    }

    /// The JSON events in the output; other lines are left out.
    static func events(in standardOutput: Data) -> [[String: Any]] {
        guard let text = String(data: standardOutput, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \Character.isNewline).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    /// The message of the last error event, as the CLI wrote it. Text of the
    /// assistant or a tool is never one.
    static func lastReportedError(provider: AgentProvider, standardOutput: Data) -> String? {
        var detail: String?
        for event in events(in: standardOutput) {
            guard let type = event["type"] as? String else { continue }
            switch (provider, type) {
            case (.codex, "error"), (.codex, "turn_error"):
                if let message = event["message"] as? String { detail = message }
            case (.codex, "turn.failed"):
                if let error = event["error"] as? [String: Any], let message = error["message"] as? String { detail = message }
            case (.claude, "result") where event["is_error"] as? Bool == true:
                if let message = event["result"] as? String {
                    detail = message
                } else if let errors = event["errors"] as? [String], let first = errors.first {
                    detail = first
                }
            case (.claude, "error"):
                if let message = event["message"] as? String { detail = message }
            default:
                continue
            }
        }
        return detail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true ? nil : detail
    }

    static func lastErrorOutputLine(_ standardError: Data) -> String? {
        String(decoding: standardError, as: UTF8.self)
            .split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
    }

    static func sanitizedDetail(_ detail: String) -> String? {
        let cleaned = OutputRedactor.redact(detail)
            .unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == " " }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 500 ? String(cleaned.prefix(500)) + "…" : cleaned
    }

    public static func parse(provider: AgentProvider, data: Data, truncated: Bool = false) throws -> ProviderOutput {
        guard !truncated, let text = String(data: data, encoding: .utf8) else {
            throw AgentBridgeError.unsupportedProviderOutput(provider)
        }
        switch provider {
        case .codex: return try parseCodex(text)
        case .claude: return try parseClaude(text)
        case .local: throw AgentBridgeError.unsupportedProviderOutput(.local)
        }
    }

    private static func parseCodex(_ text: String) throws -> ProviderOutput {
        var finalText = ""
        var sessionID: String?
        var completed = false
        var tokenUsage: TokenUsage?
        for line in text.split(whereSeparator: \Character.isNewline) {
            if completed { throw AgentBridgeError.unsupportedProviderOutput(.codex) }
            guard let data = String(line).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else {
                throw AgentBridgeError.unsupportedProviderOutput(.codex)
            }
            switch type {
            case "thread.started":
                sessionID = event["thread_id"] as? String
            case "item.completed":
                // Codex can send progress messages ("I'll inspect the repository…")
                // before its answer. Only the last message is the answer, as with
                // `codex exec --output-last-message` and Claude's `result`; joining
                // them glued the progress text onto chat replies and broke every
                // caller that expects the answer to be exactly one JSON object.
                if let item = event["item"] as? [String: Any], item["type"] as? String == "agent_message",
                   let message = item["text"] as? String {
                    finalText = message
                }
            case "turn.completed":
                completed = true
                // Codex's input total includes the cached part.
                if let usage = event["usage"] as? [String: Any],
                   let input = tokenCount(usage["input_tokens"]),
                   let output = tokenCount(usage["output_tokens"]) {
                    let cached = min(input, tokenCount(usage["cached_input_tokens"]) ?? 0)
                    tokenUsage = TokenUsage(inputTokens: input - cached, cachedInputTokens: cached, outputTokens: output)
                }
            case "turn.failed", "error", "turn_error":
                throw AgentBridgeError.providerFailed(.codex, "The service reported that the session failed.")
            default:
                if event["error"] != nil { throw AgentBridgeError.providerFailed(.codex, "The service reported an error.") }
            }
        }
        guard completed, !finalText.isEmpty else { throw AgentBridgeError.unsupportedProviderOutput(.codex) }
        return ProviderOutput(text: finalText, providerSessionID: sessionID, tokenUsage: tokenUsage)
    }

    private static func parseClaude(_ text: String) throws -> ProviderOutput {
        var finalText = ""
        var sessionID: String?
        var actualCostUSD: Double?
        var tokenUsage: TokenUsage?
        var succeeded = false
        for line in text.split(whereSeparator: \Character.isNewline) {
            if succeeded { throw AgentBridgeError.unsupportedProviderOutput(.claude) }
            guard let data = String(line).data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else {
                throw AgentBridgeError.unsupportedProviderOutput(.claude)
            }
            if let candidate = event["session_id"] as? String { sessionID = candidate }
            switch type {
            case "result":
                if event["is_error"] as? Bool == true {
                    throw AgentBridgeError.providerFailed(.claude, "The service reported a session error.")
                }
                let subtype = event["subtype"] as? String
                guard subtype == "success" else { throw AgentBridgeError.providerFailed(.claude, "The service reported that the session failed.") }
                succeeded = true
                if let result = event["result"] as? String { finalText = result }
                if let rawCost = event["total_cost_usd"] {
                    guard let cost = rawCost as? NSNumber,
                          CFGetTypeID(cost) != CFBooleanGetTypeID(),
                          cost.doubleValue.isFinite, cost.doubleValue >= 0 else {
                        throw AgentBridgeError.providerFailed(.claude, "The service returned an unconfirmed charge. The budget remains reserved, and the run will not be marked successful.")
                    }
                    actualCostUSD = cost.doubleValue
                }
                if let usage = event["usage"] as? [String: Any],
                   let input = tokenCount(usage["input_tokens"]),
                   let output = tokenCount(usage["output_tokens"]) {
                    tokenUsage = TokenUsage(
                        inputTokens: input,
                        cachedInputTokens: tokenCount(usage["cache_read_input_tokens"]) ?? 0,
                        cacheWriteTokens: tokenCount(usage["cache_creation_input_tokens"]) ?? 0,
                        outputTokens: output
                    )
                }
            case "stream_event":
                if let eventBody = event["event"] as? [String: Any],
                   let delta = eventBody["delta"] as? [String: Any],
                   delta["type"] as? String == "text_delta",
                   let fragment = delta["text"] as? String {
                    finalText += fragment
                }
            case "error":
                throw AgentBridgeError.providerFailed(.claude, "The service reported an error.")
            case "system":
                if let subtype = event["subtype"] as? String, subtype.lowercased().contains("error") {
                    throw AgentBridgeError.providerFailed(.claude, "The service reported an error.")
                }
            default:
                break
            }
        }
        guard succeeded, !finalText.isEmpty else { throw AgentBridgeError.unsupportedProviderOutput(.claude) }
        return ProviderOutput(text: finalText, providerSessionID: sessionID, actualCostUSD: actualCostUSD, tokenUsage: tokenUsage)
    }

    /// Token counts only inform the usage dashboard, so a malformed one is left
    /// out instead of failing a run that otherwise succeeded.
    private static func tokenCount(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue >= 0, number.doubleValue <= Double(Int32.max),
              number.doubleValue.rounded() == number.doubleValue else { return nil }
        return number.intValue
    }
}
