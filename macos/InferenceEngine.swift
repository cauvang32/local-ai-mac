import Foundation

enum InferenceEvent {
    case status(String)
    case sources([DocSource])
    case thinking(String)
    case delta(String)
    case toolStart(name: String, label: String)
    case toolResult(name: String, ok: Bool, summary: String)
    case done(fullText: String, fullThinking: String, stats: MessageStats)
    case error(String)
}

struct InferenceRequest {
    var messages: [[String: Any]] // OpenAI-style user/assistant history
    var providerID: String = ""   // "" = local on-device
    var lang: String = "General"
    var useDocs: Bool = false
    var useTools: Bool = true
    var enableThinking: Bool = false
    var imageDataURL: String = ""
    var maxTokens: Int = 2400
    var temperature: Double = 0.25
    var customSystemPrompt: String? = nil
    var userQueryForRAG: String = ""
}

typealias ToolApprovalHandler = @Sendable (_ toolName: String, _ group: String, _ title: String, _ details: String) async -> (approved: Bool, allowSession: Bool)

final class InferenceEngine {
    static let shared = InferenceEngine()

    private struct ResolvedEndpoint {
        let label: String
        let apiType: String // "openai" or "anthropic"
        let url: URL
        let model: String
        let apiKey: String
        let isLocal: Bool
    }

    private struct ParsedToolCall {
        let id: String
        let name: String
        let argumentsJSON: String
    }

    // MARK: - System Prompts
    static func buildSystemPrompt(lang: String, toolsEnabled: Bool, computerUseEnabled: Bool, terminalEnabled: Bool) -> String {
        let nowDF = DateFormatter()
        nowDF.dateFormat = "EEEE, yyyy-MM-dd HH:mm"
        let nowStr = nowDF.string(from: Date())

        var base: String
        switch lang {
        case "General":
            base = "You are Local AI, a fast, accurate, native macOS assistant running on the user's Mac. Current local date/time: \(nowStr). Match the user's language (English, Vietnamese, etc.). Be concise, structured, and directly helpful."
        case "Writing":
            base = "You are a skilled editor and writer. Match the user's language, preserve original meaning and tone, and return crisp, publication-ready text."
        default:
            base = "You are a senior \(lang) engineer on macOS. Provide idiomatic, production-ready code with clear explanations and exact edge-case handling."
        }

        if toolsEnabled {
            base += "\n\nYou have live native macOS tools (Weather, Apple Calendar, Apple Reminders, Apple Notes, Apple Music, Google Chrome/Safari tabs, Apple Messages, Apple Mail, Contacts, Finder, System Status, and My Files). Call tools whenever real-time personal or Mac information is needed, and chain multiple tools across steps when helpful."
            if terminalEnabled {
                base += " Terminal commands are enabled; prefer safe read-only inspection first and keep commands clean and targeted."
            }
            if computerUseEnabled {
                base += " Computer Use is enabled: first call inspect_active_app_ui or capture_screen_context to observe UI coordinates before gui_click/gui_type_text/gui_press_hotkey/gui_scroll. Never attempt to interact with macOS Security, Privacy, Keychain, or password fields."
            }
        }
        return base
    }

    // MARK: - Endpoint Resolution (Cloud or Local Auto-Wake)
    private func resolveEndpoint(providerID: String, onEvent: (InferenceEvent) -> Void) async -> Result<ResolvedEndpoint, Error> {
        if !providerID.isEmpty, let p = ProviderStore.shared.get(id: providerID) {
            if p.apiType == "anthropic" {
                let uStr = p.baseURL.hasSuffix("/messages") ? p.baseURL : "\(p.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/messages"
                guard let url = URL(string: uStr) else {
                    return .failure(makeError("Invalid Anthropic URL: \(p.baseURL)"))
                }
                return .success(ResolvedEndpoint(label: "Cloud · \(p.name)", apiType: "anthropic", url: url, model: p.model, apiKey: p.apiKey, isLocal: false))
            } else {
                let base = p.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let uStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
                guard let url = URL(string: uStr) else {
                    return .failure(makeError("Invalid provider URL: \(p.baseURL)"))
                }
                return .success(ResolvedEndpoint(label: "Cloud · \(p.name)", apiType: "openai", url: url, model: p.model, apiKey: p.apiKey, isLocal: false))
            }
        }

        let cfg = SettingsStore.shared.load()
        let mgr = LlamaEngineManager.shared

        // 1. Check already-running local servers
        let llamaHealthOK = await mgr.httpOK("\(LlamaEngineManager.llamaHost)/health", timeout: 0.4)
        let llamaModelsOK = llamaHealthOK ? true : await mgr.httpOK("\(LlamaEngineManager.llamaHost)/v1/models", timeout: 0.4)
        if llamaModelsOK {
            let modelName = mgr.activeGGUF.isEmpty ? "local-model" : mgr.activeGGUF
            return .success(ResolvedEndpoint(
                label: "llama-server (\(modelName))",
                apiType: "openai",
                url: URL(string: "\(LlamaEngineManager.llamaHost)/v1/chat/completions")!,
                model: modelName,
                apiKey: "",
                isLocal: true
            ))
        }

        let ollamaVersionOK = (cfg.defaultBackend == "auto") ? await mgr.httpOK("\(LlamaEngineManager.ollamaHost)/api/version", timeout: 0.4) : false
        if cfg.defaultBackend == "ollama" || ollamaVersionOK {
            let snap = await mgr.probeStatus()
            if snap.ollamaRunning {
                let model = !cfg.defaultOllamaModel.isEmpty ? cfg.defaultOllamaModel : (snap.ollamaModels.first ?? "llama3.2")
                return .success(ResolvedEndpoint(
                    label: "Ollama (\(model))",
                    apiType: "openai",
                    url: URL(string: "\(LlamaEngineManager.ollamaHost)/v1/chat/completions")!,
                    model: model,
                    apiKey: "",
                    isLocal: true
                ))
            }
        }

        if await mgr.httpOK("\(LlamaEngineManager.lmStudioHost)/v1/models", timeout: 0.35) {
            return .success(ResolvedEndpoint(
                label: "LM Studio",
                apiType: "openai",
                url: URL(string: "\(LlamaEngineManager.lmStudioHost)/v1/chat/completions")!,
                model: "local-model",
                apiKey: "",
                isLocal: true
            ))
        }

        if await mgr.httpOK("\(LlamaEngineManager.mlxHost)/v1/models", timeout: 0.35) {
            return .success(ResolvedEndpoint(
                label: "MLX Server",
                apiType: "openai",
                url: URL(string: "\(LlamaEngineManager.mlxHost)/v1/chat/completions")!,
                model: "default",
                apiKey: "",
                isLocal: true
            ))
        }

        // 2. Auto-wake llama-server seamlessly!
        if cfg.autoWake {
            onEvent(.status("Waking local AI engine…"))
            if await mgr.ensureLlamaRunning(cpuOnly: cfg.cpuOnly) {
                let modelName = mgr.activeGGUF.isEmpty ? "local-model" : mgr.activeGGUF
                return .success(ResolvedEndpoint(
                    label: "llama-server (\(modelName))",
                    apiType: "openai",
                    url: URL(string: "\(LlamaEngineManager.llamaHost)/v1/chat/completions")!,
                    model: modelName,
                    apiKey: "",
                    isLocal: true
                ))
            }
        }

        return .failure(makeError("No local AI engine is running. Open Settings → Engine & Models to install llama-server & download a model, or select a Cloud provider."))
    }

    // MARK: - Main Streaming Chat + Continuous Multi-Step Tool Loop
    func streamChat(
        request: InferenceRequest,
        sessionApprovedGroups: Set<String> = [],
        approvalHandler: ToolApprovalHandler? = nil,
        onEvent: @escaping (InferenceEvent) -> Void
    ) async {
        let t0 = CFAbsoluteTimeGetCurrent()
        LlamaEngineManager.shared.beginRequest()
        defer { LlamaEngineManager.shared.endRequest() }

        let endpointRes = await resolveEndpoint(providerID: request.providerID, onEvent: onEvent)
        guard case .success(let ep) = endpointRes else {
            if case .failure(let err) = endpointRes {
                onEvent(.error(err.localizedDescription))
            }
            return
        }

        let cfg = SettingsStore.shared.load()
        let stats = SQLiteStore.shared.getStats()
        let hasIndexedFiles = stats.chunkCount > 0

        // Optional My Files RAG injection
        var sources: [DocSource] = []
        var ragContext = ""
        if request.useDocs && hasIndexedFiles {
            let query = !request.userQueryForRAG.isEmpty ? request.userQueryForRAG : extractLastUserText(from: request.messages)
            if !query.isEmpty {
                SQLiteStore.shared.refreshIfStale()
                let hits = SQLiteStore.shared.searchDocs(query: query, limit: 5)
                if !hits.isEmpty {
                    sources = hits.map { DocSource(filePath: $0.filePath, startLine: $0.startLine, endLine: $0.endLine) }
                    onEvent(.sources(sources))
                    var blocks: [String] = []
                    for (idx, h) in hits.enumerated() {
                        blocks.append("[\(idx + 1)] \(h.filePath) (lines \(h.startLine)-\(h.endLine)):\n\(h.content)")
                    }
                    ragContext = "\n\nRelevant snippets from the user's indexed My Files:\n" + blocks.joined(separator: "\n\n")
                }
            }
        }

        let useTools = request.useTools && cfg.macToolsEnabled
        let enabledMap = cfg.enabledTools
        let toolSchemas: [[String: Any]] = useTools
            ? MacToolsManager.shared.openAIToolSchemas(enabledGroups: enabledMap, hasIndexedFiles: hasIndexedFiles)
            : []

        let sysPrompt = (request.customSystemPrompt ?? Self.buildSystemPrompt(
            lang: request.lang,
            toolsEnabled: !toolSchemas.isEmpty,
            computerUseEnabled: enabledMap["computer_use"] ?? false,
            terminalEnabled: enabledMap["terminal"] ?? false
        )) + ragContext

        // Assemble working message list
        var workingMsgs: [[String: Any]] = []
        if ep.apiType == "openai" {
            workingMsgs.append(["role": "system", "content": sysPrompt])
        }
        for (i, m) in request.messages.enumerated() {
            let isLastUser = (i == request.messages.count - 1) && ((m["role"] as? String) == "user")
            if isLastUser && !request.imageDataURL.isEmpty {
                let textStr = (m["content"] as? String) ?? ""
                if ep.apiType == "anthropic" {
                    let (mime, b64) = parseDataURL(request.imageDataURL)
                    workingMsgs.append([
                        "role": "user",
                        "content": [
                            ["type": "image", "source": ["type": "base64", "media_type": mime, "data": b64]],
                            ["type": "text", "text": textStr.isEmpty ? "Describe this image." : textStr],
                        ],
                    ])
                } else {
                    workingMsgs.append([
                        "role": "user",
                        "content": [
                            ["type": "text", "text": textStr.isEmpty ? "Describe this image." : textStr],
                            ["type": "image_url", "image_url": ["url": request.imageDataURL]],
                        ],
                    ])
                }
            } else {
                workingMsgs.append(m)
            }
        }

        var localApprovedGroups = sessionApprovedGroups
        var fullAnswer = ""
        var fullThinking = ""
        var approxTokens = 0
        let maxSteps = 8

        for step in 0..<maxSteps {
            if Task.isCancelled { return }
            let allowToolsThisStep = !toolSchemas.isEmpty && (step < maxSteps - 1)

            let stepResult: Result<(text: String, thinking: String, toolCalls: [ParsedToolCall], tokens: Int), Error>
            if ep.apiType == "anthropic" {
                stepResult = await runAnthropicStep(
                    endpoint: ep,
                    systemPrompt: sysPrompt,
                    messages: workingMsgs,
                    toolSchemas: allowToolsThisStep ? toolSchemas : [],
                    maxTokens: request.maxTokens,
                    temperature: request.temperature,
                    onEvent: onEvent
                )
            } else {
                stepResult = await runOpenAIStep(
                    endpoint: ep,
                    messages: workingMsgs,
                    toolSchemas: allowToolsThisStep ? toolSchemas : [],
                    maxTokens: request.maxTokens,
                    temperature: request.temperature,
                    enableThinking: request.enableThinking,
                    onEvent: onEvent
                )
            }

            guard case .success(let res) = stepResult else {
                if case .failure(let err) = stepResult {
                    if !Task.isCancelled {
                        onEvent(.error(err.localizedDescription))
                    }
                }
                return
            }

            approxTokens += res.tokens
            if !res.thinking.isEmpty {
                fullThinking += (fullThinking.isEmpty ? "" : "\n") + res.thinking
            }

            var calls = res.toolCalls
            var stepText = res.text
            if calls.isEmpty && allowToolsThisStep {
                let (parsedCalls, cleanedText) = extractXMLToolCalls(from: stepText)
                if !parsedCalls.isEmpty {
                    calls = parsedCalls
                    stepText = cleanedText
                }
            }

            if calls.isEmpty {
                fullAnswer += stepText
                let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - t0)
                let finalTokens = max(approxTokens, max(1, fullAnswer.count / 4))
                let st = MessageStats(
                    tokens: finalTokens,
                    elapsedS: (elapsed * 100).rounded() / 100,
                    tps: (Double(finalTokens) / elapsed * 10).rounded() / 10,
                    backend: ep.label
                )
                onEvent(.done(fullText: fullAnswer, fullThinking: fullThinking, stats: st))
                return
            }

            // Record assistant tool_calls turn and execute each tool sequentially
            if ep.apiType == "anthropic" {
                var assistantBlocks: [[String: Any]] = []
                if !stepText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    assistantBlocks.append(["type": "text", "text": stepText])
                }
                for tc in calls {
                    let argObj = parseJSONObject(tc.argumentsJSON)
                    assistantBlocks.append([
                        "type": "tool_use",
                        "id": tc.id,
                        "name": tc.name,
                        "input": argObj,
                    ])
                }
                workingMsgs.append(["role": "assistant", "content": assistantBlocks])

                var toolResultBlocks: [[String: Any]] = []
                for tc in calls {
                    if Task.isCancelled { return }
                    let outDict = await executeToolWithApproval(
                        call: tc,
                        enabledGroups: enabledMap,
                        approvedGroups: &localApprovedGroups,
                        approvalHandler: approvalHandler,
                        onEvent: onEvent
                    )
                    let outStr = toCompactJSONString(outDict)
                    toolResultBlocks.append([
                        "type": "tool_result",
                        "tool_use_id": tc.id,
                        "content": outStr,
                    ])
                }
                workingMsgs.append(["role": "user", "content": toolResultBlocks])
            } else {
                let oaToolCalls: [[String: Any]] = calls.map { tc in
                    [
                        "id": tc.id,
                        "type": "function",
                        "function": ["name": tc.name, "arguments": tc.argumentsJSON],
                    ]
                }
                workingMsgs.append([
                    "role": "assistant",
                    "content": stepText,
                    "tool_calls": oaToolCalls,
                ])

                for tc in calls {
                    if Task.isCancelled { return }
                    let outDict = await executeToolWithApproval(
                        call: tc,
                        enabledGroups: enabledMap,
                        approvedGroups: &localApprovedGroups,
                        approvalHandler: approvalHandler,
                        onEvent: onEvent
                    )
                    workingMsgs.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "name": tc.name,
                        "content": toCompactJSONString(outDict),
                    ])
                }
            }
        }

        let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - t0)
        let st = MessageStats(
            tokens: max(approxTokens, max(1, fullAnswer.count / 4)),
            elapsedS: (elapsed * 100).rounded() / 100,
            tps: (Double(max(1, approxTokens)) / elapsed * 10).rounded() / 10,
            backend: ep.label
        )
        onEvent(.done(fullText: fullAnswer, fullThinking: fullThinking, stats: st))
    }

    private func executeToolWithApproval(
        call: ParsedToolCall,
        enabledGroups: [String: Bool],
        approvedGroups: inout Set<String>,
        approvalHandler: ToolApprovalHandler?,
        onEvent: @escaping (InferenceEvent) -> Void
    ) async -> [String: Any] {
        let args = parseJSONObject(call.argumentsJSON)
        let group = MacToolsManager.shared.toolGroup(for: call.name)
        let label = MacToolsManager.shared.friendlyLabel(name: call.name, arguments: args)
        onEvent(.toolStart(name: call.name, label: label))

        if group != "core" && !(enabledGroups[group] ?? false) {
            let err = "Tool '\(call.name)' is disabled in Settings → Mac Apps & Tools."
            onEvent(.toolResult(name: call.name, ok: false, summary: err))
            return ["ok": false, "error": err]
        }

        let check = MacToolsManager.shared.requiresApproval(name: call.name, arguments: args)
        if check.needsApproval && !approvedGroups.contains(check.group) {
            if let handler = approvalHandler {
                onEvent(.status("Waiting for your approval: \(check.title)…"))
                let decision = await handler(call.name, check.group, check.title, check.details)
                if Task.isCancelled || !decision.approved {
                    let msg = "Action declined by user."
                    onEvent(.toolResult(name: call.name, ok: false, summary: msg))
                    return ["ok": false, "error": msg]
                }
                if decision.allowSession {
                    approvedGroups.insert(check.group)
                }
            } else {
                let msg = "Approval required for \(check.title), but no interactive prompt is attached."
                onEvent(.toolResult(name: call.name, ok: false, summary: msg))
                return ["ok": false, "error": msg]
            }
        }

        let result: [String: Any] = await Task.detached(priority: .userInitiated) {
            MacToolsManager.shared.execute(name: call.name, arguments: args)
        }.value

        let ok = (result["ok"] as? Bool) ?? false
        let summary = (result["summary"] as? String) ?? (result["error"] as? String) ?? (ok ? "Done" : "Failed")
        onEvent(.toolResult(name: call.name, ok: ok, summary: summary))
        return result
    }

    // MARK: - OpenAI-Compatible SSE Streaming Step
    private func runOpenAIStep(
        endpoint: ResolvedEndpoint,
        messages: [[String: Any]],
        toolSchemas: [[String: Any]],
        maxTokens: Int,
        temperature: Double,
        enableThinking: Bool,
        onEvent: @escaping (InferenceEvent) -> Void
    ) async -> Result<(text: String, thinking: String, toolCalls: [ParsedToolCall], tokens: Int), Error> {
        var payload: [String: Any] = [
            "model": endpoint.model,
            "messages": messages,
            "max_tokens": maxTokens,
            "temperature": temperature,
            "stream": true,
        ]
        if !toolSchemas.isEmpty {
            payload["tools"] = toolSchemas
            payload["tool_choice"] = "auto"
        }
        if endpoint.isLocal && !enableThinking {
            payload["chat_template_kwargs"] = ["enable_thinking": false]
        }

        var req = URLRequest(url: endpoint.url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !endpoint.apiKey.isEmpty {
            req.setValue("Bearer \(endpoint.apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var bodyLines: [String] = []
                for try await l in bytes.lines {
                    bodyLines.append(l)
                    if bodyLines.count >= 20 { break }
                }
                let rawErr = bodyLines.joined(separator: " ")
                // Auto-retry once without tools if local server/model rejects tool parameter
                if !toolSchemas.isEmpty && (http.statusCode == 400 || http.statusCode == 422 || rawErr.lowercased().contains("tool")) {
                    return await runOpenAIStep(
                        endpoint: endpoint,
                        messages: messages,
                        toolSchemas: [],
                        maxTokens: maxTokens,
                        temperature: temperature,
                        enableThinking: enableThinking,
                        onEvent: onEvent
                    )
                }
                return .failure(makeError("HTTP \(http.statusCode): \(String(rawErr.prefix(320)))"))
            }

            var textAccum = ""
            var thinkingAccum = ""
            var inThinkTag = false
            var tagBuffer = ""
            var tokens = 0
            var toolBuilders: [Int: (id: String, name: String, args: String)] = [:]
            var hasSeenToolCalls = false

            for try await rawLine in bytes.lines {
                if Task.isCancelled { break }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if jsonStr == "[DONE]" { break }
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let choices = obj["choices"] as? [[String: Any]],
                      let first = choices.first,
                      let delta = first["delta"] as? [String: Any] else { continue }

                if let rc = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !rc.isEmpty {
                    thinkingAccum += rc
                    tokens += 1
                    onEvent(.thinking(rc))
                }

                if let tcs = delta["tool_calls"] as? [[String: Any]], !tcs.isEmpty {
                    hasSeenToolCalls = true
                    for tc in tcs {
                        let idx = (tc["index"] as? Int) ?? 0
                        var cur = toolBuilders[idx] ?? (id: "call_\(idx)_\(UUID().uuidString.prefix(6))", name: "", args: "")
                        if let id = tc["id"] as? String, !id.isEmpty { cur.id = id }
                        if let fn = tc["function"] as? [String: Any] {
                            if let nm = fn["name"] as? String { cur.name += nm }
                            if let ag = fn["arguments"] as? String { cur.args += ag }
                        }
                        toolBuilders[idx] = cur
                    }
                }

                if let content = delta["content"] as? String, !content.isEmpty {
                    tokens += 1
                    // Parse inline <think>...</think> blocks cleanly
                    tagBuffer += content
                    while !tagBuffer.isEmpty {
                        if inThinkTag {
                            if let endRange = tagBuffer.range(of: "</think>") {
                                let part = String(tagBuffer[..<endRange.lowerBound])
                                if !part.isEmpty {
                                    thinkingAccum += part
                                    onEvent(.thinking(part))
                                }
                                tagBuffer = String(tagBuffer[endRange.upperBound...])
                                inThinkTag = false
                            } else if tagBuffer.count > 12 {
                                let safeEnd = tagBuffer.index(tagBuffer.endIndex, offsetBy: -9)
                                let part = String(tagBuffer[..<safeEnd])
                                thinkingAccum += part
                                onEvent(.thinking(part))
                                tagBuffer = String(tagBuffer[safeEnd...])
                                break
                            } else {
                                break
                            }
                        } else {
                            if let startRange = tagBuffer.range(of: "<think>") {
                                let before = String(tagBuffer[..<startRange.lowerBound])
                                if !before.isEmpty {
                                    textAccum += before
                                    if !hasSeenToolCalls && !before.contains("<tool_call>") { onEvent(.delta(before)) }
                                }
                                tagBuffer = String(tagBuffer[startRange.upperBound...])
                                inThinkTag = true
                            } else if tagBuffer.count > 12 {
                                let safeEnd = tagBuffer.index(tagBuffer.endIndex, offsetBy: -8)
                                let part = String(tagBuffer[..<safeEnd])
                                textAccum += part
                                if !hasSeenToolCalls && !textAccum.contains("<tool_call>") { onEvent(.delta(part)) }
                                tagBuffer = String(tagBuffer[safeEnd...])
                                break
                            } else {
                                break
                            }
                        }
                    }
                }
            }

            if !tagBuffer.isEmpty {
                if inThinkTag {
                    thinkingAccum += tagBuffer
                    onEvent(.thinking(tagBuffer))
                } else {
                    textAccum += tagBuffer
                    if !hasSeenToolCalls && !textAccum.contains("<tool_call>") { onEvent(.delta(tagBuffer)) }
                }
            }

            let parsed = toolBuilders.keys.sorted().compactMap { idx -> ParsedToolCall? in
                guard let b = toolBuilders[idx], !b.name.isEmpty else { return nil }
                return ParsedToolCall(id: b.id, name: b.name, argumentsJSON: b.args.isEmpty ? "{}" : b.args)
            }
            return .success((textAccum, thinkingAccum, parsed, tokens))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Anthropic Messages SSE Streaming Step
    private func runAnthropicStep(
        endpoint: ResolvedEndpoint,
        systemPrompt: String,
        messages: [[String: Any]],
        toolSchemas: [[String: Any]],
        maxTokens: Int,
        temperature: Double,
        onEvent: @escaping (InferenceEvent) -> Void
    ) async -> Result<(text: String, thinking: String, toolCalls: [ParsedToolCall], tokens: Int), Error> {
        var payload: [String: Any] = [
            "model": endpoint.model,
            "system": systemPrompt,
            "messages": messages,
            "max_tokens": maxTokens,
            "temperature": temperature,
            "stream": true,
        ]
        if !toolSchemas.isEmpty {
            let antTools: [[String: Any]] = toolSchemas.compactMap { s in
                guard let fn = s["function"] as? [String: Any],
                      let name = fn["name"] as? String else { return nil }
                return [
                    "name": name,
                    "description": (fn["description"] as? String) ?? "",
                    "input_schema": (fn["parameters"] as? [String: Any]) ?? ["type": "object", "properties": [:]],
                ]
            }
            payload["tools"] = antTools
        }

        var req = URLRequest(url: endpoint.url, timeoutInterval: 180)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(endpoint.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                var bodyLines: [String] = []
                for try await l in bytes.lines {
                    bodyLines.append(l)
                    if bodyLines.count >= 20 { break }
                }
                return .failure(makeError("Anthropic HTTP \(http.statusCode): \(String(bodyLines.joined(separator: " ").prefix(320)))"))
            }

            var textAccum = ""
            var thinkingAccum = ""
            var tokens = 0
            var activeTools: [Int: (id: String, name: String, json: String)] = [:]

            for try await rawLine in bytes.lines {
                if Task.isCancelled { break }
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let jsonStr = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let evType = obj["type"] as? String else { continue }

                if evType == "content_block_start",
                   let idx = obj["index"] as? Int,
                   let block = obj["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use" {
                    let id = (block["id"] as? String) ?? "toolu_\(idx)"
                    let name = (block["name"] as? String) ?? ""
                    activeTools[idx] = (id: id, name: name, json: "")
                } else if evType == "content_block_delta",
                          let idx = obj["index"] as? Int,
                          let delta = obj["delta"] as? [String: Any],
                          let dType = delta["type"] as? String {
                    if dType == "text_delta", let txt = delta["text"] as? String, !txt.isEmpty {
                        textAccum += txt
                        tokens += 1
                        onEvent(.delta(txt))
                    } else if dType == "thinking_delta", let th = delta["thinking"] as? String, !th.isEmpty {
                        thinkingAccum += th
                        tokens += 1
                        onEvent(.thinking(th))
                    } else if dType == "input_json_delta", let part = delta["partial_json"] as? String {
                        if var cur = activeTools[idx] {
                            cur.json += part
                            activeTools[idx] = cur
                        }
                    }
                }
            }

            let parsed = activeTools.keys.sorted().compactMap { idx -> ParsedToolCall? in
                guard let t = activeTools[idx], !t.name.isEmpty else { return nil }
                return ParsedToolCall(id: t.id, name: t.name, argumentsJSON: t.json.isEmpty ? "{}" : t.json)
            }
            return .success((textAccum, thinkingAccum, parsed, tokens))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Provider Connection Test
    func testProvider(_ p: CloudProvider) async -> (Bool, String) {
        let req = InferenceRequest(
            messages: [["role": "user", "content": "Reply with OK only."]],
            providerID: p.id,
            useDocs: false,
            useTools: false,
            maxTokens: 24,
            temperature: 0.0
        )
        var outText = ""
        var errMsg = ""
        await streamChat(request: req) { ev in
            switch ev {
            case .delta(let d): outText += d
            case .done(let full, _, _): outText = full
            case .error(let e): errMsg = e
            default: break
            }
        }
        if !errMsg.isEmpty { return (false, errMsg) }
        return (true, "Connected (\(p.model)): \(String(outText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)))")
    }

    // MARK: - Synchronous Writing Transform (macOS Right-Click Services)
    func runSyncTransform(mode: String, text: String) -> String? {
        let instruction: String
        switch mode {
        case "proofread": instruction = "Fix grammar, spelling, and punctuation without changing meaning or language. Return ONLY the corrected text."
        case "rewrite": instruction = "Rewrite this clearly, naturally, and professionally while keeping the same language. Return ONLY the rewritten text."
        case "concise": instruction = "Make this noticeably shorter and tighter while keeping key facts and language. Return ONLY the shortened text."
        case "translate": instruction = "Translate between English and Vietnamese (if Vietnamese -> natural English; if English or another language -> natural Vietnamese). Return ONLY the translation."
        default: instruction = "Improve this text and return ONLY the result."
        }

        let sem = DispatchSemaphore(value: 0)
        var output: String?
        Task.detached(priority: .userInitiated) {
            let req = InferenceRequest(
                messages: [["role": "user", "content": text]],
                providerID: "",
                lang: "Writing",
                useDocs: false,
                useTools: false,
                maxTokens: 1400,
                temperature: 0.2,
                customSystemPrompt: instruction
            )
            await self.streamChat(request: req) { ev in
                if case .done(let full, _, _) = ev {
                    let clean = full.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { output = clean }
                }
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 90.0)
        return output
    }

    // MARK: - Cloud Audio Transcription (OpenAI / Groq Whisper Multipart)
    func transcribeAudioWithCloud(wavURL: URL, language: String) async -> (Bool, String) {
        let all = ProviderStore.shared.loadAll()
        guard let provider = all.first(where: { $0.preset == "openai" || $0.preset == "groq" }) ?? all.first(where: { $0.apiType == "openai" && !$0.apiKey.isEmpty }) else {
            return (false, "Configure an OpenAI or Groq provider in Settings → Cloud Providers to use Cloud Whisper.")
        }
        guard let audioData = try? Data(contentsOf: wavURL) else {
            return (false, "Could not read recorded WAV file.")
        }
        let base = provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/audio/transcriptions") else {
            return (false, "Invalid provider base URL.")
        }
        let model = CloudPreset.find(provider.preset).audioModel.isEmpty ? "whisper-1" : CloudPreset.find(provider.preset).audioModel
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        appendField("model", model)
        if !language.isEmpty {
            let iso = language.components(separatedBy: CharacterSet(charactersIn: "-_")).first ?? language
            appendField("language", iso)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"voice.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return (false, "Cloud Whisper HTTP error: \(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let txt = obj["text"] as? String {
                return (true, txt.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return (false, "Unexpected Cloud Whisper response.")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - Helpers
    private func extractXMLToolCalls(from text: String) -> ([ParsedToolCall], String) {
        guard text.contains("<tool_call>") else { return ([], text) }
        guard let rx = try? NSRegularExpression(pattern: "<tool_call>\\s*(\\{[\\s\\S]*?\\})\\s*</tool_call>", options: []) else {
            return ([], text)
        }
        let ns = text as NSString
        let matches = rx.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return ([], text) }
        var out: [ParsedToolCall] = []
        for (idx, m) in matches.enumerated() where m.numberOfRanges > 1 {
            let raw = ns.substring(with: m.range(at: 1))
            if let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
               let name = obj["name"] as? String, !name.isEmpty {
                let args = (obj["arguments"] as? [String: Any]) ?? [:]
                out.append(ParsedToolCall(id: "xml_\(idx)_\(UUID().uuidString.prefix(5))", name: name, argumentsJSON: toCompactJSONString(args)))
            }
        }
        let cleaned = rx.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (out, cleaned)
    }

    private func extractLastUserText(from messages: [[String: Any]]) -> String {
        for m in messages.reversed() where (m["role"] as? String) == "user" {
            if let s = m["content"] as? String { return s }
        }
        return ""
    }

    private func parseDataURL(_ dataURL: String) -> (String, String) {
        guard let comma = dataURL.firstIndex(of: ",") else { return ("image/png", dataURL) }
        let meta = String(dataURL[..<comma])
        let b64 = String(dataURL[dataURL.index(after: comma)...])
        var mime = "image/png"
        if let semi = meta.firstIndex(of: ";"), let colon = meta.firstIndex(of: ":"), colon < semi {
            mime = String(meta[meta.index(after: colon)..<semi])
        }
        return (mime, b64)
    }

    private func parseJSONObject(_ raw: String) -> [String: Any] {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    private func toCompactJSONString(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private func makeError(_ message: String) -> NSError {
        NSError(domain: "LocalAI", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
