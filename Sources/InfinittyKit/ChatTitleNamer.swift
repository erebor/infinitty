import Foundation

/// Cheap, one-shot chat naming. The thread stays "New chat" until the first
/// prompt; this then asks Haiku (or the next cheap model that is actually
/// configured) for a short title. Failures fall back to the first prompt line.
protocol ChatTitleNaming: AnyObject {
    func name(firstPrompt: String, completion: @escaping (String?) -> Void)
}

final class ChatTitleNamer: ChatTitleNaming {
    static let haikuModel = "claude-haiku-4-5"
    static let openAIMiniModel = "gpt-4o-mini"
    static let timeout: TimeInterval = 8

    static let systemPrompt = """
        Name this chat in 2 to 6 words a person would recognize later. \
        Title Case. Reply with the title only — no quotes, no period, no emoji.
        """

    var anthropicKey: String?
    var openAIKey: String?
    var openAIBaseURL: String
    var session: URLSession
    var appleNamer: ((String) async -> String?)?

    init(
        config: AppConfig,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        session: URLSession? = nil,
        appleNamer: ((String) async -> String?)? = nil
    ) {
        anthropicKey = Self.nonBlank(environment["ANTHROPIC_API_KEY"])
        openAIKey = Self.nonBlank(config.aiKey)
            ?? Self.nonBlank(environment["OPENAI_API_KEY"])
        openAIBaseURL = Self.nonBlank(config.aiBaseURL) ?? "https://api.openai.com"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeout
        config.timeoutIntervalForResource = Self.timeout
        self.session = session ?? URLSession(configuration: config)
        self.appleNamer = appleNamer
    }

    func name(firstPrompt: String, completion: @escaping (String?) -> Void) {
        let prompt = String(firstPrompt.prefix(500))
        if let key = anthropicKey {
            postAnthropic(key: key, prompt: prompt) { [weak self] titled in
                if let titled { completion(titled); return }
                self?.nameWithoutAnthropic(prompt: prompt, completion: completion)
            }
            return
        }
        nameWithoutAnthropic(prompt: prompt, completion: completion)
    }

    private func nameWithoutAnthropic(
        prompt: String, completion: @escaping (String?) -> Void
    ) {
        if let key = openAIKey {
            postOpenAI(key: key, prompt: prompt) { [weak self] titled in
                if let titled { completion(titled); return }
                self?.nameWithApple(prompt: prompt, completion: completion)
            }
            return
        }
        nameWithApple(prompt: prompt, completion: completion)
    }

    private func nameWithApple(
        prompt: String, completion: @escaping (String?) -> Void
    ) {
        guard let appleNamer else {
            completion(nil)
            return
        }
        Task {
            let titled = await appleNamer(prompt)
            completion(Self.sanitize(titled ?? ""))
        }
    }

    private func postAnthropic(
        key: String, prompt: String, completion: @escaping (String?) -> Void
    ) {
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": Self.haikuModel,
            "max_tokens": 32,
            "system": Self.systemPrompt,
            "messages": [
                ["role": "user", "content": prompt],
            ],
        ])
        session.dataTask(with: request) { data, _, _ in
            completion(Self.parseAnthropic(data))
        }.resume()
    }

    private func postOpenAI(
        key: String, prompt: String, completion: @escaping (String?) -> Void
    ) {
        let base = openAIBaseURL
        let urlStr = base.hasSuffix("/chat/completions") ? base
            : base.hasSuffix("/v1") ? base + "/chat/completions"
            : base + "/v1/chat/completions"
        guard let url = URL(string: urlStr) else {
            completion(nil)
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "model": Self.openAIMiniModel,
            "temperature": 0.2,
            "max_tokens": 24,
            "messages": [
                ["role": "system", "content": Self.systemPrompt],
                ["role": "user", "content": prompt],
            ],
        ])
        session.dataTask(with: request) { data, _, _ in
            completion(Self.parseOpenAI(data))
        }.resume()
    }

    static func parseAnthropic(_ data: Data?) -> String? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]]
        else { return nil }
        let text = content.compactMap { $0["text"] as? String }.joined(separator: " ")
        return sanitize(text)
    }

    static func parseOpenAI(_ data: Data?) -> String? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else { return nil }
        return sanitize(content)
    }

    static func sanitize(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\"") && text.hasSuffix("\""), text.count >= 2 {
            text = String(text.dropFirst().dropLast())
        }
        text = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, ".!?,;:".contains(last) {
            text.removeLast()
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.split(whereSeparator: \.isWhitespace)
        if words.count > 8 {
            text = words.prefix(8).joined(separator: " ")
        }
        if text.count > 42 {
            let end = text.index(text.startIndex, offsetBy: 41)
            text = String(text[..<end]).trimmingCharacters(in: .whitespaces) + "…"
        }
        guard !text.isEmpty, text.lowercased() != "new chat" else { return nil }
        let lowered = text.lowercased()
        if lowered.hasPrefix("i can't") || lowered.hasPrefix("as an ai") {
            return nil
        }
        return text
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
