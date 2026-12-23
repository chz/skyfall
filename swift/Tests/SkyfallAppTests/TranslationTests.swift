import Foundation
import Testing
@testable import SkyfallApp

@Test func translationWaitsForFinalOutput() throws {
    var transcript = TranslationTranscript()
    let input = Data(#"{"type":"session.input_transcript.delta","delta":"Safari-ni aç"}"#.utf8)
    let first = Data(#"{"type":"session.output_transcript.delta","delta":"Open "}"#.utf8)
    let second = Data(#"{"type":"session.output_transcript.delta","delta":"Safari."}"#.utf8)
    let end = Data(#"{"type":"session.closed"}"#.utf8)
    let interim = try [input, first, second].compactMap { try transcript.consume($0) }
    #expect(interim.isEmpty)
    let final = try transcript.consume(end)
    #expect(final == "Open Safari.")
}

@Test func translationRejectsEmptyOrFailedSessions() {
    var transcript = TranslationTranscript()
    for event in ["error", "session.error", "session.closed", "session.output_transcript.delta"] {
        #expect(throws: TranslationError.self) {
            try transcript.consume(Data("{\"type\":\"\(event)\"}".utf8))
        }
    }
}

@Test func stopMustBeStandalone() {
    #expect(TranslationTranscript.isStop("Dayan!"))
    #expect(TranslationTranscript.isStop("Stop."))
    #expect(!TranslationTranscript.isStop("Don't stop."))
    #expect(!TranslationTranscript.isStop("Stop the music."))
}

@Test func realtimeSessionUpdateIsValidJSON() throws {
    let json = try RealtimeTranslation.sessionUpdate()
    let event = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    #expect(event["type"] as? String == "session.update")
    let session = try #require(event["session"] as? [String: [String: [String: String]]])
    #expect(session["audio"]?["output"]?["language"] == "en")
}

@Test func realtimeErrorsShowOnlySafeCodes() {
    var transcript = TranslationTranscript()
    let failure = Data(#"{"type":"error","error":{"code":"invalid_api_key","message":"secret"}} "#.utf8)
    do {
        _ = try transcript.consume(failure)
        Issue.record("Expected server error")
    } catch {
        #expect(error.localizedDescription.contains("invalid_api_key"))
        #expect(!error.localizedDescription.contains("secret"))
    }
}

@Test func realtimeRequiresAcknowledgement() throws {
    var state = TranslationTranscript()
    _ = try state.consume(Data(#"{"type":"session.created"}"#.utf8))
    #expect(!state.ready)
    _ = try state.consume(Data(#"{"type":"session.updated","session":{"type":"translation"}}"#.utf8))
    #expect(state.ready)
}

@Test func realtimeRecognizesErrorsWithoutEventType() {
    var state = TranslationTranscript()
    let data = Data(#"{"error":{"code":"model_not_found","message":"secret"}}"#.utf8)
    do {
        _ = try state.consume(data)
        Issue.record("Expected a model access error")
    } catch {
        #expect(error.localizedDescription.contains("model_not_found"))
        #expect(!error.localizedDescription.contains("secret"))
    }
}

@Test func realtimeDiagnosesFoundationErrorsWithoutLeakingDetails() {
    let failure = NSError(domain: "Audio", code: 42, userInfo: [NSLocalizedDescriptionKey: "secret"])
    let audio = TranslationError.diagnose(failure, at: "Mikrofon").localizedDescription
    #expect(audio.contains("Mikrofon") && audio.contains("42") && !audio.contains("secret"))
    let denied = TranslationError.diagnose(failure, at: "Setup", http: 403)
    #expect(denied.localizedDescription.contains("403"))
}
