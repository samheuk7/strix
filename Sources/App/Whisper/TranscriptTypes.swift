import Foundation

// Raw recognizer output shared by WhisperBackend and TranscriptPostProcessor.
// Kept in its own file so the subtitle core can be compiled and tested without the rest of the app.

struct WordToken: Codable, Hashable, Sendable {
    var text: String
    var start: Double
    var end: Double
    var prob: Double
}

struct RawSegment: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var tokens: [WordToken]
    var avgProb: Double
    var noSpeechProb: Double
}
