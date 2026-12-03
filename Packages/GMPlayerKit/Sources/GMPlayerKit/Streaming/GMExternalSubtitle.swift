//
//  GMExternalSubtitle.swift
//  Parses external subtitle files (.srt, .vtt, .ass, .ssa, .sbv, .sub, .ttml/.xml)
//  into timed cues and renders HLS-compatible WebVTT segments (X-TIMESTAMP-MAP)
//  aligned with fMP4 tfdt = 0 on demand.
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
        case emptyOrUnsupported(String)

        public var errorDescription: String? {
            switch self {
            case .unreadableFile:
                "Could not read subtitle file."
            case let .emptyOrUnsupported(detail):
                "No valid subtitles found (\(detail)). Supported: SRT, VTT, ASS/SSA, SBV, SUB, TTML."
            }
        }
    }

    /// Load and parse an external subtitle file from disk (handles iCloud/File Provider
    /// coordination when needed).
    public static func load(from url: URL) throws -> GMExternalSubtitle {
        let data = try readCoordinatedData(from: url)
        guard !data.isEmpty else {
            throw LoadError.emptyOrUnsupported("\(url.lastPathComponent), 0 bytes")
        }
        // Detect ZIP / GZIP archives early with a clear hint.
        if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            throw LoadError.emptyOrUnsupported("\(url.lastPathComponent) is a ZIP archive — unzip it first")
        }
        if data.starts(with: [0x1F, 0x8B]) {
            throw LoadError.emptyOrUnsupported("\(url.lastPathComponent) is GZIP-compressed — decompress it first")
        }

        guard let rawText = decodeText(data) else {
            throw LoadError.unreadableFile
        }
        let ext = url.pathExtension.lowercased()
        let parsed = parse(text: rawText, fileExtension: ext)
        guard !parsed.isEmpty else {
            let preview = rawText
                .prefix(48)
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw LoadError.emptyOrUnsupported("\(url.lastPathComponent), \(data.count) B, starts with: \"\(preview)\"")
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        let displayName = baseName.isEmpty ? "External Subtitles" : baseName
        let lang = inferLanguage(from: baseName)
        return GMExternalSubtitle(name: displayName, language: lang, cues: parsed)
    }

    /// Render a single HLS WebVTT segment containing all cues overlapping [start, end).
    public func webVTT(start: Double, end: Double) -> Data {
        // Align WebVTT LOCAL 00:00:00.000 with fMP4 tfdt = 0 (MPEGTS:0).
        var out = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:0,LOCAL:00:00:00.000\n\n"
        for cue in cues {
            if cue.start >= end { break }
            if cue.end > start && cue.start < end {
                out += "\(Self.formatVTTTime(cue.start)) --> \(Self.formatVTTTime(cue.end))\n"
                out += "\(cue.text)\n\n"
            }
        }
        return Data(out.utf8)
    }

    // MARK: - Reading & Decoding

    private static func readCoordinatedData(from url: URL) throws -> Data {
        var coordError: NSError?
        var readResult: Result<Data, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordError) { coordinatedURL in
            readResult = Result { try Data(contentsOf: coordinatedURL) }
        }
        if let coordError { throw coordError }
        if let readResult { return try readResult.get() }
        return try Data(contentsOf: url)
    }

    private static func decodeText(_ data: Data) -> String? {
        // 1. Explicit BOM checks first (before UTF-8, because NUL bytes are valid UTF-8).
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            if let s = String(data: data.dropFirst(3), encoding: .utf8) { return sanitizeDecoded(s) }
        } else if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            if let s = String(data: data.dropFirst(4), encoding: .utf32LittleEndian) { return sanitizeDecoded(s) }
        } else if data.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            if let s = String(data: data.dropFirst(4), encoding: .utf32BigEndian) { return sanitizeDecoded(s) }
        } else if data.starts(with: [0xFF, 0xFE]) {
            if let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) { return sanitizeDecoded(s) }
        } else if data.starts(with: [0xFE, 0xFF]) {
            if let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) { return sanitizeDecoded(s) }
        }

        // 2. Detect BOM-less UTF-16 (many 0x00 bytes in the first 256 bytes).
        let sampleCount = min(data.count, 256)
        if sampleCount >= 4 {
            var evenNuls = 0
            var oddNuls = 0
            for idx in 0 ..< sampleCount {
                let byte = data[data.index(data.startIndex, offsetBy: idx)]
                if byte == 0 {
                    if idx % 2 == 0 { evenNuls += 1 } else { oddNuls += 1 }
                }
            }
            if evenNuls + oddNuls >= sampleCount / 4 {
                let enc: String.Encoding = oddNuls >= evenNuls ? .utf16LittleEndian : .utf16BigEndian
                if let s = String(data: data, encoding: enc) { return sanitizeDecoded(s) }
            }
        }

        // 3. UTF-8, then legacy Western / Spanish encodings.
        for enc in [String.Encoding.utf8, .windowsCP1252, .isoLatin1, .macOSRoman] {
            if let s = String(data: data, encoding: enc) {
                return sanitizeDecoded(s)
            }
        }
        return nil
    }

    private static func sanitizeDecoded(_ s: String) -> String {
        s
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\0", with: "")
    }

    // MARK: - Parsing

    static func parse(text: String, fileExtension ext: String) -> [Cue] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var cues: [Cue] = []

        if ext == "ass" || ext == "ssa" {
            cues = parseASS(normalized)
        } else if ext == "ttml" || ext == "dfxp" || ext == "xml" || ext == "itt" {
            cues = parseTTML(normalized)
        } else if ext == "sbv" {
            cues = parseCommaTimed(normalized)
        }

        // Standard SRT / WebVTT pass.
        if cues.isEmpty {
            cues = parseSRTOrVTT(normalized)
        }
        // Fallback: ASS/SSA even if extension wasn't .ass/.ssa.
        if cues.isEmpty, normalized.range(of: "Dialogue:", options: .caseInsensitive) != nil {
            cues = parseASS(normalized)
        }
        // Fallback: SBV / SubViewer ("00:00:01.000,00:00:04.000").
        if cues.isEmpty {
            cues = parseCommaTimed(normalized)
        }
        // Fallback: MicroDVD ("{123}{456}Text").
        if cues.isEmpty {
            cues = parseMicroDVD(normalized)
        }
        // Fallback: TTML / XML ("<p begin=... end=...>").
        if cues.isEmpty, normalized.contains("<p") {
            cues = parseTTML(normalized)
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
                    if parseArrowLine(bodyLine) != nil {
                        break
                    }
                    // If this line is a bare numeric cue index right before the next timing line, stop.
                    if i + 1 < lines.count,
                       Int(bodyLine.trimmingCharacters(in: .whitespaces)) != nil,
                       parseArrowLine(lines[i + 1]) != nil
                    {
                        break
                    }
                    bodyLines.append(bodyLine)
                    i += 1
                }
                let cleaned = cleanText(bodyLines.joined(separator: "\n"))
                if !cleaned.isEmpty {
                    let finalEnd = end > start ? end : start + 2.0
                    cues.append(Cue(start: start, end: finalEnd, text: cleaned))
                }
            } else {
                i += 1
            }
        }
        return cues
    }

    private static func parseASS(_ text: String) -> [Cue] {
        var cues: [Cue] = []
        var startCol = 1
        var endCol = 2
        var textCol = 9
        var inEvents = false

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower == "[events]" {
                inEvents = true
                continue
            }
            if line.hasPrefix("[") && lower != "[events]" {
                inEvents = false
                continue
            }
            if inEvents, lower.hasPrefix("format:") {
                let cols = line.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let sIdx = cols.firstIndex(of: "start") { startCol = sIdx }
                if let eIdx = cols.firstIndex(of: "end") { endCol = eIdx }
                if let tIdx = cols.firstIndex(of: "text") { textCol = tIdx }
                continue
            }
            guard lower.hasPrefix("dialogue:") else { continue }
            let payload = line.dropFirst("dialogue:".count).trimmingCharacters(in: .whitespaces)
            let fields = splitMax(payload, separator: ",", maxSplits: textCol)
            guard fields.count > textCol,
                  let start = parseTimestamp(fields[startCol]),
                  let end = parseTimestamp(fields[endCol])
            else { continue }
            var body = fields[textCol]
            body = stripASSOverrideTags(body)
            body = body
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            let cleaned = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                let finalEnd = end > start ? end : start + 2.0
                cues.append(Cue(start: start, end: finalEnd, text: cleaned))
            }
        }
        return cues
    }

    /// Parse SBV / SubViewer format: "0:00:01.000,0:00:04.000\nText\n\n".
    private static func parseCommaTimed(_ text: String) -> [Cue] {
        let lines = text.components(separatedBy: "\n")
        var cues: [Cue] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            let pair = line.split(separator: ",", maxSplits: 1)
            if pair.count == 2,
               let start = parseTimestamp(String(pair[0])),
               let end = parseTimestamp(String(pair[1]))
            {
                i += 1
                var bodyLines: [String] = []
                while i < lines.count {
                    let b = lines[i]
                    if b.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    bodyLines.append(b)
                    i += 1
                }
                let joined = bodyLines.joined(separator: "\n")
                    .replacingOccurrences(of: "[br]", with: "\n", options: .caseInsensitive)
                let cleaned = cleanText(joined)
                if !cleaned.isEmpty {
                    cues.append(Cue(start: start, end: end > start ? end : start + 2.0, text: cleaned))
                }
            } else {
                i += 1
            }
        }
        return cues
    }

    /// Parse MicroDVD ".sub" format: "{startFrame}{endFrame}Line 1|Line 2".
    private static func parseMicroDVD(_ text: String) -> [Cue] {
        let fps = 23.976
        var cues: [Cue] = []
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{") else { continue }
            let chars = Array(line)
            guard let close1 = chars.firstIndex(of: "}"),
                  close1 + 1 < chars.count,
                  chars[close1 + 1] == "{",
                  let close2 = chars[(close1 + 2)...].firstIndex(of: "}")
            else { continue }
            let f1Str = String(chars[1 ..< close1])
            let f2Str = String(chars[(close1 + 2) ..< close2])
            guard let f1 = Double(f1Str), let f2 = Double(f2Str), f2 > f1 else { continue }
            let body = String(chars[(close2 + 1)...]).replacingOccurrences(of: "|", with: "\n")
            let cleaned = cleanText(body)
            if !cleaned.isEmpty {
                cues.append(Cue(start: f1 / fps, end: f2 / fps, text: cleaned))
            }
        }
        return cues
    }

    /// Parse TTML / DFXP / iTT XML subtitles: `<p begin="..." end="...">...</p>`.
    private static func parseTTML(_ text: String) -> [Cue] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<p\b([^>]*)>(.*?)</p>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var cues: [Cue] = []
        for m in matches where m.numberOfRanges >= 3 {
            let attrs = ns.substring(with: m.range(at: 1))
            let inner = ns.substring(with: m.range(at: 2))
            guard let beginStr = xmlAttr("begin", in: attrs),
                  let start = parseTTMLTime(beginStr)
            else { continue }
            let end: Double
            if let endStr = xmlAttr("end", in: attrs), let parsedEnd = parseTTMLTime(endStr) {
                end = parsedEnd
            } else if let durStr = xmlAttr("dur", in: attrs), let dur = parseTTMLTime(durStr) {
                end = start + dur
            } else {
                end = start + 3.0
            }
            let withBreaks = inner.replacingOccurrences(
                of: #"<br\s*/?>"#,
                with: "\n",
                options: [.regularExpression, .caseInsensitive]
            )
            let stripped = withBreaks.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            let decoded = decodeXMLEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
            if !decoded.isEmpty {
                cues.append(Cue(start: start, end: end > start ? end : start + 2.0, text: decoded))
            }
        }
        return cues
    }

    private static func xmlAttr(_ name: String, in attrs: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"\b"# + name + #"\s*=\s*["']([^"']+)["']"#,
            options: .caseInsensitive
        ) else { return nil }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2
        else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func parseTTMLTime(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasSuffix("t"), let ticks = Double(s.dropLast()) {
            return ticks / 10_000_000.0
        }
        if s.hasSuffix("ms"), let ms = Double(s.dropLast(2)) {
            return ms / 1000.0
        }
        if s.hasSuffix("s"), let sec = Double(s.dropLast()) {
            return sec
        }
        return parseTimestamp(s)
    }

    private static func decodeXMLEntities(_ s: String) -> String {
        s
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private static func parseArrowLine(_ line: String) -> (Double, Double)? {
        let separators = ["-->", "—>", "==>", "->"]
        for sep in separators {
            guard let arrowRange = line.range(of: sep) else { continue }
            let leftFull = line[..<arrowRange.lowerBound].trimmingCharacters(in: .whitespaces)
            let rightFull = line[arrowRange.upperBound...].trimmingCharacters(in: .whitespaces)
            // Take the last whitespace token on the left (tolerates an inline cue index)
            // and the first whitespace token on the right (strips WebVTT/SRT cue settings).
            let left = leftFull.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            let right = rightFull.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if let s = parseTimestamp(left), let e = parseTimestamp(right) {
                return (s, e)
            }
        }
        return nil
    }

    /// Parse "HH:MM:SS,mmm", "HH:MM:SS.mmm", "HH:MM:SS:mmm", "H:MM:SS.cc", "MM:SS.mmm", or "HH:MM:SS".
    private static func parseTimestamp(_ raw: String) -> Double? {
        let s = raw
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":")
        switch parts.count {
        case 2:
            guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
            return max(0, m * 60.0 + sec)
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
            return max(0, h * 3600.0 + m * 60.0 + sec)
        case 4:
            // "HH:MM:SS:mmm" or frame-based "HH:MM:SS:ff"
            guard let h = Double(parts[0]), let m = Double(parts[1]),
                  let sec = Double(parts[2]), let tail = Double(parts[3])
            else { return nil }
            let frac = parts[3].count >= 3 ? (tail / 1000.0) : (tail / 30.0)
            return max(0, h * 3600.0 + m * 60.0 + sec + frac)
        default:
            return nil
        }
    }

    private static func cleanText(_ text: String) -> String {
        stripASSOverrideTags(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strip ASS/SSA `{...}` override blocks (e.g. `{\an8}`, `{\i1}`) while preserving text.
    private static func stripASSOverrideTags(_ text: String) -> String {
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
