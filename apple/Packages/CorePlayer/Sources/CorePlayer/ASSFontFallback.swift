import Foundation
import CoreText

/// libass may resolve a Windows font to a Latin-only font even with a CJK
/// fallback directory. Scope the override to dialogue text, never ASS commands.
enum ASSFontFallback {
    private static let tokens = try! NSRegularExpression(
        pattern: #"\{[^}]*\}|[\p{Han}\u3000-\u303F\uFF01-\uFF60\u2014\u2026\u2018-\u201D]+"#)
    private static let changes = try! NSRegularExpression(pattern: #"\\(fn|r|p)([^\\}]*)"#)

    static func applying(to text: String, family: String) -> String {
        var output = ""
        output.reserveCapacity(text.utf8.count)
        var styles: [String: String] = [:]
        var fonts: [String: CTFont] = [:]
        func supports(_ name: String, _ run: Substring) -> Bool {
            guard !name.isEmpty else { return false }
            let face = fonts[name] ?? CTFontCreateWithName(name as CFString, 16, nil)
            fonts[name] = face
            let units = Array(run.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            return CTFontGetGlyphsForCharacters(face, units, &glyphs, units.count)
        }
        var textField = 9
        var styleField = 3
        var events = false
        // Split on scalars to retain CRLF, LF and CR without normalizing the file.
        let scalars = text.unicodeScalars
        var start = scalars.startIndex
        func appendLine(_ line: String) {
            let trimmed = line.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
            if trimmed.first == "[" { events = trimmed.lowercased().hasPrefix("[events]") }
            if !events, trimmed.prefix(6).lowercased() == "style:" {
                let fields = trimmed.dropFirst(6).split(separator: ",", maxSplits: 2)
                if fields.count >= 2 {
                    styles[fields[0].trimmingCharacters(in: .whitespaces)] = fields[1].trimmingCharacters(in: .whitespaces)
                }
            }
            if events, trimmed.prefix(7).lowercased() == "format:" {
                let fields = trimmed.dropFirst(7).split(separator: ",")
                if fields.last?.trimmingCharacters(in: .whitespaces).lowercased() == "text" {
                    textField = fields.count - 1
                    styleField = fields.firstIndex { $0.trimmingCharacters(in: .whitespaces).lowercased() == "style" } ?? 3
                }
            }
            guard trimmed.prefix(9).lowercased() == "dialogue:" else { output += line; return }
            let fields = line.split(separator: ",", maxSplits: textField, omittingEmptySubsequences: false)
            guard fields.count == textField + 1, let body = fields.last else { output += line; return }
            output += line[..<body.startIndex]
            let value = String(body)
            let style = styleField < textField ? fields[styleField].trimmingCharacters(in: .whitespaces) : ""
            var activeStyle = style
            var font = ""
            var drawing = false
            var cursor = value.startIndex
            for match in tokens.matches(in: value, range: NSRange(value.startIndex..., in: value)) {
                guard let range = Range(match.range, in: value) else { continue }
                output += value[cursor..<range.lowerBound]
                let part = value[range]
                if part.first == "{" {
                    for change in changes.matches(in: value, range: match.range) {
                        guard let key = Range(change.range(at: 1), in: value),
                              let argument = Range(change.range(at: 2), in: value) else { continue }
                        let name = value[argument].trimmingCharacters(in: .whitespaces)
                        switch value[key] {
                        case "fn": font = name
                        case "r": font = ""; activeStyle = name.isEmpty ? style : name; drawing = false
                        case "p": if let mode = Int(name) { drawing = mode > 0 }
                        default: break
                        }
                    }
                    output += part
                } else if drawing || font == family || supports(font.isEmpty ? styles[activeStyle] ?? "" : font, part) {
                    output += part
                } else {
                    output += "{\\fn" + family + "}" + part + "{\\fn" + font + "}"
                }
                cursor = range.upperBound
            }
            output += value[cursor...]
        }
        for index in scalars.indices where scalars[index] == "\n" || scalars[index] == "\r" {
            appendLine(String(scalars[start..<index]))
            output.unicodeScalars.append(scalars[index])
            start = scalars.index(after: index)
        }
        appendLine(String(scalars[start...]))
        return output
    }
}
