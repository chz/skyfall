import Foundation

enum TranslationError: LocalizedError {
    case microphone, connection, empty, timeout, overflow
    var errorDescription: String? {
        switch self {
        case .microphone: "Mikrofonu və ona giriş icazəsini yoxla."
        case .connection: "OpenAI bağlantısını, API açarını və balansı yoxla."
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
        case "error", "session.error": throw TranslationError.connection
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

    static func translate(key: String, audio: Audio) async throws -> String {
        let url = URL(string: "wss://api.openai.com/v1/realtime/translations?model=gpt-realtime-translate")!
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: request)
        socket.resume()
        return try await withTaskCancellationHandler {
            try await socket.send(.string(#"{"type":"session.update","session":{"audio":{"output":{"language":"en"}}}"#))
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
