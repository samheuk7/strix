import Foundation

/// Non-speech sound tags for viewers who can't hear the audio.
///
/// When non-speech tokens aren't suppressed, Whisper writes tags such as `[Music]`, `(laughs)`,
/// `*applause*`, `(음악)`, `【音楽】` or bare `♪`. This turns the common ones into one consistent,
/// localized form, e.g. `[음악]` in a Korean subtitle, and leaves anything else as written.
enum SoundTags {
    enum Kind: CaseIterable {
        case music, laughter, applause

        /// Lowercased fragments that identify the kind in Whisper's output (several languages).
        var keywords: [String] {
            switch self {
            case .music: return ["music", "musique", "bgm", "song", "singing", "음악", "노래", "音楽", "音乐", "歌"]
            case .laughter: return ["laugh", "chuckl", "giggl", "웃음", "웃는", "笑"]
            case .applause: return ["applause", "clapping", "cheer", "박수", "환호", "拍手", "掌声", "歓声"]
            }
        }

        func label(for language: String) -> String {
            switch (self, SoundTags.languageCode(language)) {
            case (.music, "ko"): return "음악"
            case (.laughter, "ko"): return "웃음"
            case (.applause, "ko"): return "박수"
            case (.music, "ja"): return "音楽"
            case (.laughter, "ja"): return "笑い"
            case (.applause, "ja"): return "拍手"
            case (.music, "zh"): return "音乐"
            case (.laughter, "zh"): return "笑声"
            case (.applause, "zh"): return "掌声"
            case (.music, _): return "Music"
            case (.laughter, _): return "Laughter"
            case (.applause, _): return "Applause"
            }
        }
    }

    static func languageCode(_ language: String) -> String {
        String(language.lowercased().prefix { $0 != "-" && $0 != "_" })
    }

    static func kind(of inner: String) -> Kind? {
        let lower = inner.lowercased()
        return Kind.allCases.first { kind in kind.keywords.contains { lower.contains($0) } }
    }

    private static let noteCharacters: Set<Character> = ["♪", "♫", "♬", "♩", "🎵", "🎶"]
    // [..] (..) （..） 【..】 *..*, at most 24 characters inside so dialogue in parentheses isn't caught.
    private static let tagPattern = try! NSRegularExpression(
        pattern: #"[\[(（【]\s*([^\[\]()（）【】\n]{1,24}?)\s*[\])）】]|\*([^*\n]{1,24})\*"#
    )

    /// Rewrites the sound tags in `text` in one consistent form. A line of only music notes becomes
    /// the music tag. Other text is left as it is.
    static func normalize(_ text: String, language: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.allSatisfy({ noteCharacters.contains($0) || $0.isWhitespace }) {
            return "[\(Kind.music.label(for: language))]"
        }
        let ns = trimmed as NSString
        var out = ""
        var cursor = 0
        for m in tagPattern.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
            let innerRange = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
            let inner = ns.substring(with: innerRange).trimmingCharacters(in: .whitespaces)
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let lowerInner = inner.lowercased()
            if lowerInner.contains("blank_audio") || lowerInner == "silence" || lowerInner == "침묵" {
                // Whisper's marker for "nothing here", not a sound.
            } else if let kind = kind(of: inner) {
                out += "[\(kind.label(for: language))]"
            } else {
                // Unknown: could be a speaker note or a year in parentheses, so leave it exactly as written.
                out += ns.substring(with: m.range)
            }
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Text without its `[ ]` sound tags, for the plain (non-SDH) subtitle. Parenthesised words stay.
    static func strip(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.replacingOccurrences(of: #"\[[^\]\n]*\]"#, with: " ", options: .regularExpression)
                .split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// The plain subtitle made from an SDH one: tags removed, tag-only cues dropped, timings unchanged.
    static func plainCues(from sdh: [Cue]) -> [Cue] {
        sdh.compactMap { cue in
            var c = cue
            c.text = strip(cue.text)
            return c.text.isEmpty ? nil : c
        }
    }

    /// True when the line is nothing but sound tags (after `normalize`), e.g. `[음악]` or `[웃음] [박수]`.
    static func isTagOnly(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("["), t.hasSuffix("]") else { return false }
        let stripped = t.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        return stripped.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
