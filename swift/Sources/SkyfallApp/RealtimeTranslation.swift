import Foundation

enum TranslationError: LocalizedError {
    case microphone, connection, empty, timeout, overflow
    case api(String), http(Int), network(Int)
    var errorDescription: String? {
        switch self {
        case .microphone: "Mikrofonu və ona giriş icazəsini yoxla."
        case .connection: "OpenAI bağlantısı kəsildi və ya cavab oxunmadı."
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

    mutating func consume(_ data: Data) throws -> String? {
        struct Event: Decodable {
            let type: String
            let delta: String?
            struct Failure: Decodable { let code: String? }
            let error: Failure?
        }
        let event = try JSONDecoder().decode(Event.self, from: data)
        switch event.type {
        case "session.output_transcript.delta":
            guard let delta = event.delta else { throw TranslationError.connection }
            text += delta
        case "session.closed":
            let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty else { throw TranslationError.empty }
            return result
        case "error", "session.error":
            // Never surface the raw message, which can contain credentials.
            let code = event.error?.code ?? "unknown"
            let safe = code.wholeMatch(of: /[a-z_0-9]{1,64}/) != nil
            throw TranslationError.api(safe ? code : "unknown")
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

    static func translate(key: String, audio: Audio) async throws -> String {
        let url = URL(string: "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate")!
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.resume()
        do {
            return try await withTaskCancellationHandler {
                try await socket.send(.string(try sessionUpdate()))
                async let result = receive(socket)
                defer { socket.cancel(with: .goingAway, reason: nil) }
                for try await chunk in audio {
                    try Task.checkCancellation()
                    let encoded = chunk.base64EncodedString()
                    try await socket.send(.string(#"{"type":"session.input_audio_buffer.append","audio":"\#(encoded)"}"#))
                }
                try await socket.send(.string(#"{"type":"session.close"}"#))
                return try await result
            } onCancel: {
                socket.cancel(with: .goingAway, reason: nil)
            }
        } catch let error as URLError {
            if let response = socket.response as? HTTPURLResponse, response.statusCode >= 400 {
                throw TranslationError.http(response.statusCode)
            }
            throw TranslationError.network(error.errorCode)
        }
    }

    private static func receive(_ socket: URLSessionWebSocketTask) async throws -> String {
        var transcript = TranslationTranscript()
        while true {
            let data: Data
            switch try await socket.receive() {
            case .string(let json): data = Data(json.utf8)
            case .data(let bytes): data = bytes
            @unknown default: throw TranslationError.connection
            }
            if let text = try transcript.consume(data) { return text }
        }
    }
}
