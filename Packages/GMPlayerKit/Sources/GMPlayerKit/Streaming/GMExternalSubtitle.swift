//
//  GMExternalSubtitle.swift
//  Parses external subtitle files (.srt, .vtt, .ass, .ssa) into timed cues and
//  renders HLS-compatible WebVTT segments (with X-TIMESTAMP-MAP) on demand.
//

import Foundation

public struct GMExternalSubtitle: Sendable, Equatable {
    public struct Cue: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let text: String

        public init(start: Double, end: Double, text: String) {
            self.start = start
            self.end = end
            self.text = text
        }
    }

    public let name: String
    public let language: String
    public let cues: [Cue]

    public init(name: String, language: String = "", cues: [Cue]) {
        self.name = name
        self.language = language
        self.cues = cues
    }

    public enum LoadError: Error, LocalizedError {
        case unreadableFile
        case emptyOrUnsupported

        public var errorDescription: String? {
            switch self {
            case .unreadableFile: "Could not read subtitle file."
            case .emptyOrUnsupported: "No valid subtitles found. Supported formats: SRT, VTT, ASS/SSA."
            }
        }
    }

    /// Load and parse an external subtitle file from disk.
    public static func load(from url: URL) throws -> GMExternalSubtitle {
        let data = try Data(contentsOf: url)
        guard let rawText = decodeText(data) else {
            throw LoadError.unreadableFile
        }
        let ext = url.pathExtension.lowercased()
        let parsed = parse(text: rawText, fileExtension: ext)
        guard !parsed.isEmpty else {
            throw LoadError.emptyOrUnsupported
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        let displayName = baseName.isEmpty ? "External Subtitles" : baseName
        let lang = inferLanguage(from: baseName)
        return GMExternalSubtitle(name: displayName, language: lang, cues: parsed)
    }

    /// Render a single HLS WebVTT segment containing all cues overlapping [start, end).
    public func webVTT(start: Double, end: Double) -> Data {
        var out = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:900000,LOCAL:00:00:00.000\n\n"
        for cue in cues {
            if cue.start >= end { break }
            if cue.end > start && cue.start < end {
                out += "\(Self.formatVTTTime(cue.start)) --> \(Self.formatVTTTime(cue.end))\n"
                out += "\(cue.text)\n\n"
            }
        }
        return Data(out.utf8)
    }

    // MARK: - Decoding

    private static func decodeText(_ data: Data) -> String? {
        // Strip UTF-8 BOM if present.
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes = bytes.dropFirst(3)
        }
        if let s = String(data: bytes, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        // Common legacy encodings for Spanish / Western European .srt files.
        if let s = String(data: data, encoding: .windowsCP1252) { return s }
        if let s = String(data: data, encoding: .isoLatin1) { return s }
        return nil
    }

    // MARK: - Parsing

    static func parse(text: String, fileExtension ext: String) -> [Cue] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let cues: [Cue]
        if ext == "ass" || ext == "ssa" || normalized.contains("\nDialogue:") || normalized.hasPrefix("Dialogue:") {
            cues = parseASS(normalized)
        } else {
            cues = parseSRTOrVTT(normalized)
        }
        return cues.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }
    }

    private static func parseSRTOrVTT(_ text: String) -> [Cue] {
        let lines = text.components(separatedBy: "\n")
        var cues: [Cue] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            // Skip WebVTT header / NOTE / STYLE / REGION blocks.
            if line.hasPrefix("WEBVTT") || line.hasPrefix("NOTE") || line.hasPrefix("STYLE") || line.hasPrefix("REGION") {
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                    i += 1
                }
                continue
            }
            if let (start, end) = parseArrowLine(line) {
                i += 1
                var bodyLines: [String] = []
                while i < lines.count {
                    let bodyLine = lines[i]
                    if bodyLine.trimmingCharacters(in: .whitespaces).isEmpty {
                        break
                    }
                    // Guard against malformed SRT missing blank line before next cue.
                    if bodyLine.contains("-->"), parseArrowLine(bodyLine) != nil {
                        break
                    }
                    bodyLines.append(bodyLine)
                    i += 1
                }
                let cleaned = cleanText(bodyLines.joined(separator: "\n"))
                if !cleaned.isEmpty, end > start {
                    cues.append(Cue(start: start, end: end, text: cleaned))
                }
            } else {
                i += 1
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Dialogue:") else { continue }
            let payload = line.dropFirst("Dialogue:".count).trimmingCharacters(in: .whitespaces)
            // Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
            let fields = splitMax(payload, separator: ",", maxSplits: 9)
            guard fields.count == 10,
                  let start = parseTimestamp(fields[1]),
                  let end = parseTimestamp(fields[2]),
                  end > start
            else { continue }
            var body = fields[9]
            body = stripBraces(body)
            body = body
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                cues.append(Cue(start: start, end: end, text: cleaned))
            }
        }
        return cues
    }

    private static func parseArrowLine(_ line: String) -> (Double, Double)? {
        guard let arrowRange = line.range(of: "-->") else { return nil }
        let left = line[..<arrowRange.lowerBound].trimmingCharacters(in: .whitespaces)
        let rightFull = line[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces)
        // WebVTT may append cue settings after end timestamp (e.g. "00:01:02.000 align:start").
        let right = rightFull.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        guard let s = parseTimestamp(left), let e = parseTimestamp(right) else { return nil }
        return (s, e)
    }

    /// Parse "HH:MM:SS,mmm", "HH:MM:SS.mmm", "H:MM:SS.cc", or "MM:SS.mmm".
    private static func parseTimestamp(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
            return max(0, h * 3600.0 + m * 60.0 + sec)
        } else {
            guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
            return max(0, m * 60.0 + sec)
        }
    }

    private static func cleanText(_ text: String) -> String {
        stripBraces(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripBraces(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var depth = 0
        for ch in text {
            if ch == "{" {
                depth += 1
            } else if ch == "}", depth > 0 {
                depth -= 1
            } else if depth == 0 {
                result.append(ch)
            }
        }
        return result
    }

    private static func splitMax(_ s: String, separator: Character, maxSplits: Int) -> [String] {
        var result: [String] = []
        var start = s.startIndex
        var splits = 0
        var idx = start
        while idx < s.endIndex, splits < maxSplits {
            if s[idx] == separator {
                result.append(String(s[start ..< idx]))
                start = s.index(after: idx)
                splits += 1
            }
            idx = s.index(after: idx)
        }
        result.append(String(s[start...]))
        return result
    }

    private static func formatVTTTime(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalMS = Int((clamped * 1000.0).rounded())
        let ms = totalMS % 1000
        let totalSec = totalMS / 1000
        let sec = totalSec % 60
        let min = (totalSec / 60) % 60
        let hr = totalSec / 3600
        return String(format: "%02d:%02d:%02d.%03d", hr, min, sec, ms)
    }

    /// Infer a BCP-47 language tag from common filename suffixes (e.g. "movie.es" -> "es").
    private static func inferLanguage(from baseName: String) -> String {
        let tokens = baseName.lowercased().split { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " }
        guard let last = tokens.last.map(String.init) else { return "" }
        let map: [String: String] = [
            "es": "es", "spa": "es", "esp": "es", "spanish": "es", "lat": "es", "latino": "es",
            "en": "en", "eng": "en", "english": "en",
            "fr": "fr", "fra": "fr", "fre": "fr",
            "de": "de", "deu": "de", "ger": "de",
            "it": "it", "ita": "it",
            "pt": "pt", "por": "pt",
            "ja": "ja", "jpn": "ja",
            "ko": "ko", "kor": "ko",
            "zh": "zh", "chi": "zh", "zho": "zh",
        ]
        return map[last] ?? ""
    }
}
