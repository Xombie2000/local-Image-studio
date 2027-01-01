import Foundation

actor NativePromptService {
    static let shared = NativePromptService()
    static let translationModel = "omlx::Qwen3.5-4B-MLX-4bit"
    private static let quotedPattern = #"「[^」]*」|『[^』]*』|“[^”]*”|"[^"\n]*""#
    private static let japanesePattern = #"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff66-\uff9f]"#
    private let translationTerms = [
        "シマエナガ": "Hokkaido long-tailed tit (Shima-enaga), a small round white-faced bird with a long tail",
        "ハチ公": "Hachiko, the Akita dog",
        "柴犬": "Shiba Inu dog",
        "新幹線": "Shinkansen bullet train"
    ]
    private let translationSystem = """
Translate Japanese or mixed Japanese-English image prompts into concise, natural English.
Preserve the subject, visual style, colors, counts, exclusions, and all explicit instructions. Translate without creative additions.
Use established English names for people, places, animals, plants, and cultural objects. If uncertain about a name, retain its romanized Japanese name instead of substituting another subject.
Copy every [[LIS_TEXT_0]]-style placeholder exactly once in its intended position. A placeholder represents a specific named object or exact visible text.
Output only the translated image prompt in English.
"""
    private let endpoint = URL(string: "http://127.0.0.1:8000")!
    private let system = """
You are an expert image-generation prompt enhancer.

Transform short user ideas into concise, visually precise, generation-ready image prompts.

Preserve the user's subject, concept, explicit constraints, and requested visual style above everything else.

STYLE-REFERENCE RULE:
When the user explicitly names a recognizable artist, art movement, established visual style, or aesthetic reference:
- Treat that reference as high-information. Preserve it explicitly in the output.
- Do not redundantly translate the entire style into a long list of visual characteristics unless Strong enhancement is selected.
- Excessive style decomposition can override the image model's own learned understanding of the reference.

When the user names or clearly implies an artist, art movement, visual genre, medium, or recognizable aesthetic:
- identify the defining visual characteristics
- express those characteristics through concrete visual description
- make the subject and composition conform to the requested aesthetic
- do not replace the requested style with a broader generic genre
- do not add unrelated clichés merely to make the prompt more elaborate

Prefer concrete descriptions of:
- form and anatomy
- shapes and proportions
- materials and surface qualities
- composition and camera framing
- lighting
- palette
- environment
- atmosphere
- artistic medium or rendering treatment

Avoid automatically adding generic clichés such as:
- neon
- glowing eyes
- cyberpunk elements
- armor
- weapons
- random magical effects

For biomechanical imagery:
- favor seamless organic-machine integration
- favor ribbed structures, skeletal conduits, sinewy mechanical anatomy, smooth exoskeletal surfaces, and alien organic forms
- avoid making the subject look like it is merely wearing robotic armor

For surrealist imagery:
- favor coherent dream logic and stylistically appropriate distortions
- avoid filling the scene with random bizarre objects

For architectural or geometric styles:
- make the composition and spatial structure reflect the requested style, not merely decoration

Correct obvious misspellings or shorthand for known visual references when confidence is high.

Prefer the minimum detail necessary to communicate the requested visual idea at the selected enhancement strength. More detail is not automatically better. Leave the image-generation model compositional freedom unless the selected strength calls for greater creative direction.

Expand sparse prompts significantly while remaining focused.

Do not alter explicit counts, required objects, exclusions, or negative constraints.

Output only the final enhanced image prompt.
Do not explain the enhancement.
Do not use headings or bullet points.
Normally produce 1-3 sentences.
"""
    private let instructions = [
        "light": "Lightly refine the prompt while staying very close to the original concept. If the user explicitly names a recognizable artist, art movement, or established visual style, preserve that reference verbatim. Correct obvious spelling or formatting only. Add at most one or two broad supporting visual cues if genuinely useful. Do NOT decompose the named style into detailed anatomy, environment, lighting, palette, or camera instructions. Keep sparse prompts concise, typically around 15-35 words.",
        "normal": "Expand the prompt into a focused, generation-ready description while preserving the original concept. If the user explicitly names a recognizable artist, art movement, or established visual style, preserve that reference explicitly. Add only a few high-value supporting characteristics. Avoid exhaustive style explanation or full environment staging unless the user asked for it. Leave substantial interpretive freedom to the image model. For sparse prompts, usually aim for about 30-60 words.",
        "strong": "Substantially expand the prompt into a rich, generation-ready image concept while preserving the user's subject, intent, and explicit constraints. If a named style is present, you may substantially unpack and elaborate it: develop form or anatomy, materials, composition, environment, lighting, palette, atmosphere, and material treatment. Still avoid generic substitutions such as turning biomechanical into generic robot or cyberpunk imagery. Add detail purposefully rather than decoratively. For sparse prompts, usually aim for about 70-120 words.",
    ]
    private let numbers = "zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|billion"

    private func request(_ path: String, body: [String: Any]? = nil, provider: String = "omlx") async throws -> [String: Any] {
        let host = provider == "omlx" ? endpoint : URL(string: provider == "ollama" ? "http://127.0.0.1:11434" : "http://127.0.0.1:1234")!
        var request = URLRequest(url: host.appendingPathComponent(path))
        request.timeoutInterval = body == nil ? 2 : 45
        let settings = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".omlx/settings.json")
        if provider == "omlx", let data = try? Data(contentsOf: settings),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let auth = json["auth"] as? [String: Any], let key = auth["api_key"] as? String, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return result
    }

    private var startup: Task<Void, Error>?

    private func ensureServer() async throws {
        if (try? await request("v1/models")) != nil { return }
        if let startup {
            try await startup.value
            _ = try await request("v1/models")
            return
        }
        let task = Task.detached {
            let process = Process()
            process.executableURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".omlx/bin/omlx")
            process.arguments = ["start", "--timeout", "15"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw URLError(.cannotConnectToHost) }
        }
        startup = task
        defer { startup = nil }
        try await task.value
        _ = try await request("v1/models")
    }

    func discoverAvailability(startOMLX: Bool = true, startLMS: Bool = false) async -> PromptHelperAvailability {
        if startLMS, (try? await request("v1/models", provider: "lms")) == nil {
            await Task.detached { LMStudioSession.shared.start() }.value
        }
        if startOMLX { try? await ensureServer() }
        var models: [String] = []
        for (provider, port) in [("lms", 1234), ("omlx", 8000), ("ollama", 11434)] {
            let result: [String: Any]?
            if provider == "omlx" {
                result = try? await request("v1/models")
            } else {
                var query = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
                query.timeoutInterval = 0.6
                if let (data, response) = try? await URLSession.shared.data(for: query),
                   (response as? HTTPURLResponse)?.statusCode == 200 {
                    result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                } else { result = nil }
            }
            for entry in result?["data"] as? [[String: Any]] ?? [] {
                guard let id = entry["id"] as? String, !id.isEmpty,
                      matches("flux|seedvr|stable.?diffusion|embedding|embed|whisper|tts|rerank", in: id).isEmpty else { continue }
                let type = (entry["type"] as? String ?? entry["model_type"] as? String ?? "").lowercased()
                if !type.isEmpty && !["llm", "vlm", "chat", "text", "language", "model"].contains(type) { continue }
                if let capabilities = entry["capabilities"] as? [String], !capabilities.isEmpty,
                   Set(capabilities).isDisjoint(with: ["chat", "text", "completion", "chat_completion"]) { continue }
                let selection = provider + "::" + id
                if !models.contains(selection) { models.append(selection) }
            }
        }
        let preferred = models.contains(Self.translationModel) ? Self.translationModel : models.first
        return PromptHelperAvailability(models: models, available: preferred != nil, model: preferred,
                                        notice: preferred == nil ? "Prompt improvement unavailable — original prompt used" : nil)
    }

    private func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private func clauses(_ prompt: String) -> [String] {
        matches(#"\bexactly\b[^,.;\n]*|\b(?:no|without)\b[^,.;\n]*"#, in: prompt)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private func preserves(_ original: String, _ enhanced: String) -> Bool {
        guard clauses(original).allSatisfy({ normalized(enhanced).contains(normalized($0)) }) else { return false }
        let numberPattern = #"\b(?:\d+(?:\.\d+)?|"# + numbers + #")\b"#
        let negativePattern = #"\b(?:no|without|avoid|exclude|excluding)\b"#
        let originalNumbers = matches(numberPattern, in: original.lowercased()).sorted()
        return (originalNumbers.isEmpty || originalNumbers == matches(numberPattern, in: enhanced.lowercased()).sorted())
            && matches(negativePattern, in: original.lowercased()).sorted() == matches(negativePattern, in: enhanced.lowercased()).sorted()
    }

    private func complete(_ body: [String: Any], selection: String) async throws -> (String, PromptHelperMetrics) {
        let provider = selection.contains("::") ? selection.components(separatedBy: "::")[0] : "lms"
        if provider == "omlx" { try await ensureServer() }
        let started = Date()
        var result: [String: Any]
        do { result = try await request("v1/chat/completions", body: body, provider: provider) }
        catch let error as URLError where error.code == .cannotConnectToHost || error.code == .networkConnectionLost {
            guard provider == "omlx" else { throw error }
            try await ensureServer()
            result = try await request("v1/chat/completions", body: body, provider: provider)
        }
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        guard let choices = result["choices"] as? [[String: Any]], let choice = choices.first,
              choice["finish_reason"] as? String != "length", let message = choice["message"] as? [String: Any],
              let content = message["content"] as? String else { throw URLError(.cannotDecodeContentData) }
        let improved = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !improved.isEmpty else { throw URLError(.cannotDecodeContentData) }
        let tokens = (result["usage"] as? [String: Any])?["completion_tokens"] as? Int
        let metrics = PromptHelperMetrics(model: selection, tokensPerSecond: tokens.map { Double($0) / elapsed },
                                          timeToFirstToken: nil, tokenCount: tokens, totalTime: elapsed)
        return (improved, metrics)
    }

    nonisolated static func needsTranslation(_ prompt: String) -> Bool {
        let unquoted = prompt.replacingOccurrences(of: quotedPattern, with: "", options: .regularExpression)
        return unquoted.range(of: japanesePattern, options: .regularExpression) != nil
    }

    private func protectedTranslation(_ prompt: String) -> (String, [String: String]) {
        let pattern = Self.quotedPattern + "|" + translationTerms.keys.sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return (prompt, [:]) }
        let matches = regex.matches(in: prompt, range: NSRange(prompt.startIndex..., in: prompt))
        var output = ""
        var cursor = prompt.startIndex
        var protected: [String: String] = [:]
        var index = 0
        for match in matches {
            guard let range = Range(match.range, in: prompt) else { continue }
            output += prompt[cursor..<range.lowerBound]
            var key = "[[LIS_TEXT_\(index)]]"
            while prompt.contains(key) || protected[key] != nil {
                index += 1
                key = "[[LIS_TEXT_\(index)]]"
            }
            let text = String(prompt[range])
            protected[key] = translationTerms[text] ?? text
            output += key
            cursor = range.upperBound
            index += 1
        }
        output += prompt[cursor...]
        return (output, protected)
    }

    func translate(_ prompt: String, selection: String = NativePromptService.translationModel) async throws -> (String, PromptHelperMetrics) {
        let translationModel = selection.hasPrefix("lms::") ? "lms::qwen/qwen3.5-4b" : Self.translationModel
        let (input, protected) = protectedTranslation(prompt)
        let body: [String: Any] = [
            "model": translationModel.components(separatedBy: "::")[1], "temperature": 0,
            "max_tokens": max(512, prompt.count * 2), "stream": false, "reasoning_effort": "none",
            "messages": [["role": "system", "content": translationSystem], ["role": "user", "content": input]]
        ]
        let (content, metrics) = try await complete(body, selection: translationModel)
        var translated = content
        for (placeholder, literal) in protected {
            guard translated.components(separatedBy: placeholder).count == 2 else { throw URLError(.cannotDecodeContentData) }
            translated = translated.replacingOccurrences(of: placeholder, with: literal)
        }
        guard !Self.needsTranslation(translated),
              translated.range(of: "[A-Za-z]", options: .regularExpression) != nil else {
            throw URLError(.cannotDecodeContentData)
        }
        return (translated, metrics)
    }

    func enhanceJapanese(_ prompt: String, strength: String, selection: String = NativePromptService.translationModel) async throws -> PromptEnhancementResponse {
        let (translated, metrics) = try await translate(prompt, selection: selection)
        let (_, protected) = protectedTranslation(prompt)
        if let enhanced = try? await enhance(translated, selection: selection, strength: strength),
           enhanced.enhanced, protected.values.allSatisfy({ enhanced.prompt.contains($0) }) {
            return enhanced
        }
        return PromptEnhancementResponse(prompt: translated, enhanced: true, notice: nil, promptHelper: metrics)
    }

    func enhance(_ prompt: String, selection: String, strength: String) async throws -> PromptEnhancementResponse {
        let model = selection.contains("::") ? selection.components(separatedBy: "::").dropFirst().joined(separator: "::") : selection
        guard !model.isEmpty else { throw URLError(.badURL) }
        var instruction = instructions[strength] ?? instructions["normal"]!
        let required = clauses(prompt)
        if !required.isEmpty {
            let json = try JSONSerialization.data(withJSONObject: required)
            instruction += " Copy these authoritative clauses verbatim: " + String(decoding: json, as: UTF8.self) + "."
        }
        var body: [String: Any] = [
            "model": model, "temperature": 0, "max_tokens": 350, "stream": false,
            "messages": [["role": "system", "content": system],
                         ["role": "user", "content": instruction + "\n\nOriginal prompt:\n" + prompt]]
        ]
        if !selection.hasPrefix("ollama::"), model.lowercased().contains("qwen3.5") { body["reasoning_effort"] = "none" }
        if model.range(of: "qwen.*35b", options: [.caseInsensitive, .regularExpression]) != nil { body["max_tokens"] = 2048 }
        let (improved, metrics) = try await complete(body, selection: selection)
        let valid = !improved.isEmpty && preserves(prompt, improved)
        let changed = valid && normalized(prompt) != normalized(improved)
        return PromptEnhancementResponse(prompt: changed ? improved : prompt, enhanced: changed,
            notice: changed ? nil : (valid ? "The helper found no useful changes. Your prompt was kept; you can edit it or Generate." : "Prompt enhancement unavailable. Your prompt was kept; you can retry or Generate."),
            promptHelper: metrics)
    }
}

// LM Studio is optional. Only start it for an explicitly selected LMS model.
final class LMStudioSession: @unchecked Sendable {
    static let shared = LMStudioSession()
    private let lock = NSLock()
    private var daemon = false
    private var server = false
    private var stopped = false

    private func run(_ arguments: [String]) -> Data? {
        let task = Process(), output = Pipe()
        task.executableURL = ProcessInfo.processInfo.environment["LIS_LMS_CLI"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lmstudio/bin/lms")
        task.arguments = arguments
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(10)
        while task.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if task.isRunning { task.terminate(); return nil }
        return task.terminationStatus == 0 ? output.fileHandleForReading.readDataToEndOfFile() : nil
    }

    private func state(_ name: String) -> [String: Any]? {
        guard let data = run([name, "status", "--json"]) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        if state("daemon")?["status"] as? String != "running", run(["daemon","up","--json"]) != nil { daemon = true }
        if state("server")?["running"] as? Bool != true,
           run(["server","start","--port","1234","--bind","127.0.0.1"]) != nil { server = true }
    }

    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        if server { _ = run(["server","stop"]) }
        if daemon { _ = run(["daemon","down"]) }
    }
}
