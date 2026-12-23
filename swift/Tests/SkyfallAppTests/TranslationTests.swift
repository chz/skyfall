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
