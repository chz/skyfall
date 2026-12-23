import Foundation

enum TranslationError: LocalizedError {
    case microphone, empty, timeout, overflow
    case api(String), http(Int), network(Int)
    case stage(String, Int), malformed, invalidKey

    static func diagnose(_ error: Error, at stage: String, http: Int? = nil, close: Int = 0) -> Self {
        if let known = error as? Self { return known }
        if let http, http >= 400 { return .http(http) }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain { return .network(ns.code) }
        if close > 0 { return .stage("WebSocket bağlandı", close) }
        return .stage(stage, ns.code)
    }

    var errorDescription: String? {
        switch self {
        case .microphone: "Mikrofonu və ona giriş icazəsini yoxla."
        case .stage(let name, let code): "\(name) · xəta \(code)"
        case .malformed: "Realtime cavabının formatı tanınmadı."
        case .invalidKey: "Açardakı boşluğu və ya əlavə simvolları sil."
        case .api(let code): "OpenAI xətası (\(code))."
        case .http(401): "OpenAI API açarını yoxla (HTTP 401)."
        case .http(403): "OpenAI girişə icazə vermədi (HTTP 403)."
        case .http(429): "OpenAI sorğu limitini və layihə kvotasını yoxla (HTTP 429)."
        case .http(let status): "OpenAI bağlantı xətası (HTTP \(status))."
        case .network(let code): "Şəbəkə xətası (URL \(code))."
        case .empty: "Tərcümə alınmadı. Yenidən danış."
        case .timeout: "Tərcümə vaxtı bitdi."
        case .overflow: "Səs axını kəsildi. Yenidən danış."
        }
    }
}

struct TranslationTranscript {
    private var text = ""
    private(set) var ready = false

    mutating func consume(_ data: Data) throws -> String? {
        guard let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw TranslationError.malformed
        }
        if let error = event["error"] as? [String: Any] {
            // Do not display server messages or arbitrary payloads.
            let code = (error["code"] ?? error["type"]) as? String ?? "unknown"
            let safe = code.wholeMatch(of: /[a-z_0-9]{1,64}/) != nil
            throw TranslationError.api(safe ? code : "unknown")
        }
        guard let type = event["type"] as? String else { throw TranslationError.malformed }
        switch type {
        case "session.updated": ready = true
        case "session.output_transcript.delta":
            guard let delta = event["delta"] as? String else { throw TranslationError.malformed }
            text += delta
        case "session.closed":
            let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty else { throw TranslationError.empty }
            return result
        case "error", "session.error":
            throw TranslationError.api("unknown")
        default: break
        }
        return nil
    }

    static func isStop(_ text: String) -> Bool {
        ["stop", "dayan", "dur"].contains(
            text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        )
    }
}

enum RealtimeTranslation {
    typealias Audio = AsyncThrowingStream<Data, Error>

    static func sessionUpdate() throws -> String {
        let event: [String: Any] = [
            "type": "session.update",
            "session": ["audio": ["output": ["language": "en"]]]
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    static func translate(key: String, capture: (@MainActor @Sendable () throws -> Audio)?) async throws -> String {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw TranslationError.invalidKey
        }
        let url = URL(string: "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate")!
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        return try await withTaskCancellationHandler {
            do {
                try await socket.send(.string(try sessionUpdate()))
                var setup = TranslationTranscript()
                while !setup.ready {
                    _ = try setup.consume(try await read(socket))
                }
            } catch {
                throw diagnose(error, socket, "Realtime bağlantısı")
            }
            try Task.checkCancellation()
            guard let capture else {
                try await socket.send(.string(#"{"type":"session.close"}"#))
                return ""
            }
            let audio = try await capture()
            // Observe server failures while the microphone is still running.
            return try await withThrowingTaskGroup(of: String?.self) { group in
                group.addTask {
                    do {
                        var transcript = TranslationTranscript()
                        while true {
                            if let text = try transcript.consume(try await read(socket)) { return text }
                        }
                    } catch {
                        throw diagnose(error, socket, "Cavabın alınması")
                    }
                }
                group.addTask {
                    do {
                        for try await chunk in audio {
                            try Task.checkCancellation()
                            let encoded = chunk.base64EncodedString()
                            try await socket.send(.string(#"{"type":"session.input_audio_buffer.append","audio":"\#(encoded)"}"#))
                        }
                        try await socket.send(.string(#"{"type":"session.close"}"#))
                        return nil
                    } catch {
                        throw diagnose(error, socket, "Səsin göndərilməsi")
                    }
                }
                defer {
                    group.cancelAll()
                    socket.cancel(with: .goingAway, reason: nil)
                }
                while let result = try await group.next() {
                    if let result { return result }
                }
                throw TranslationError.malformed
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private static func diagnose(_ error: Error, _ socket: URLSessionWebSocketTask, _ stage: String) -> TranslationError {
        .diagnose(error, at: stage, http: (socket.response as? HTTPURLResponse)?.statusCode,
                  close: socket.closeCode.rawValue)
    }

    private static func read(_ socket: URLSessionWebSocketTask) async throws -> Data {
        switch try await socket.receive() {
        case .string(let json): return Data(json.utf8)
        case .data(let bytes): return bytes
        @unknown default: throw TranslationError.malformed
        }
    }
}
