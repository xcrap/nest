import Foundation

/// Understands the log formats Nest shows: Caddy console output, cloudflared and MariaDB.
public enum LogLine {
    public enum Level: Equatable, Sendable { case info, warning, error }

    // MARK: - Terminal codes

    /// `text` without the colour codes, cursor movements and links meant for a terminal.
    public static func plainText(_ text: String) -> String {
        guard text.utf8.contains(escape) else { return text }
        let bytes = Array(text.utf8)
        var plain: [UInt8] = []
        plain.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == escape {
                index = endOfSequence(in: bytes, at: index) ?? index + 1
            } else {
                plain.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: plain, as: UTF8.self)
    }

    /// How many bytes at the end of `data` belong to a terminal code that is still being written.
    static func unfinishedSequenceLength(_ data: Data) -> Int {
        let tail = Array(data.suffix(512))
        var index = 0
        while let start = tail[index...].firstIndex(of: escape) {
            guard let end = endOfSequence(in: tail, at: start) else { return tail.count - start }
            index = end
        }
        return 0
    }

    private static let escape: UInt8 = 0x1B

    /// The index after the sequence starting at `start`, or nil when the bytes end inside it. An
    /// invalid byte ends the sequence without being swallowed, so no line break is ever lost.
    private static func endOfSequence(in bytes: [UInt8], at start: Int) -> Int? {
        var index = start + 1
        guard index < bytes.count else { return nil }
        switch bytes[index] {
        case UInt8(ascii: "]"): // Title or link: ends with BEL or ESC \
            index += 1
            while index < bytes.count {
                switch bytes[index] {
                case 0x07: return index + 1
                case 0x0A: return index
                case escape:
                    guard index + 1 < bytes.count else { return nil }
                    return bytes[index + 1] == UInt8(ascii: "\\") ? index + 2 : index
                default: index += 1
                }
            }
            return nil
        case UInt8(ascii: "["): // Colour or cursor: parameters, then one final byte
            index += 1
            while index < bytes.count, (0x20...0x3F).contains(bytes[index]) { index += 1 }
            guard index < bytes.count else { return nil }
            return (0x40...0x7E).contains(bytes[index]) ? index + 1 : index
        default:
            while index < bytes.count, (0x20...0x2F).contains(bytes[index]) { index += 1 }
            guard index < bytes.count else { return nil }
            return (0x30...0x7E).contains(bytes[index]) ? index + 1 : index
        }
    }

    // MARK: - Meaning

    /// The severity a line states, or nil when it states none (such as a stack trace line).
    public static func level(of line: String) -> Level? {
        let head = line.prefix(120)
        guard head.first?.isNumber == true else { return nil }
        if let caddy = Array(head.utf8).withUnsafeBufferPointer(caddyHeader) { return level(named: caddy.level) }
        let words = head.split(separator: " ", maxSplits: 4)
        if words.count > 1, let level = level(named: String(words[1])) { return level }
        return words.lazy.compactMap { word in
            word.hasPrefix("[") && word.hasSuffix("]") ? level(named: word.dropFirst().dropLast().uppercased()) : nil
        }.first
    }

    private static func level(named name: String) -> Level? {
        switch name {
        case "ERROR", "DPANIC", "PANIC", "FATAL", "ERR", "FTL", "PNC": .error
        case "WARN", "WARNING", "WRN": .warning
        case "INFO", "DEBUG", "INF", "DBG", "TRC", "NOTE": .info
        default: nil
        }
    }

    /// Certificate upkeep and admin requests (most of them Nest's own status checks) that went well.
    /// They are nearly the whole FrankenPHP log and bury everything worth reading.
    public static func isRoutine(_ line: String) -> Bool {
        Array(line.utf8).withUnsafeBufferPointer(isRoutine)
    }

    /// Runs on every line of a multi-megabyte log, so it reads the bytes in place.
    static func isRoutine(_ line: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let header = caddyHeader(line), level(named: header.level) == .info else { return false }
        return header.logger == "tls" || header.logger.hasPrefix("tls.") || header.logger == "admin.api"
    }

    /// Caddy's console format: time, level, logger and message, separated by tabs. The logger is
    /// cut to its first 10 bytes, enough to tell the routine ones apart without allocating.
    private static func caddyHeader(_ line: UnsafeBufferPointer<UInt8>) -> (level: String, logger: String)? {
        let tab = UInt8(ascii: "\t")
        var index = 0
        while index < line.count, index < 40, line[index] != tab { index += 1 }
        guard index < line.count, line[index] == tab else { return nil }
        index += 1
        // The level is wrapped in lowercase colour codes, so its capitals are the word itself.
        var level = ""
        let levelLimit = min(index + 24, line.count)
        while index < levelLimit, line[index] != tab {
            if line[index] >= UInt8(ascii: "A"), line[index] <= UInt8(ascii: "Z") {
                level.unicodeScalars.append(Unicode.Scalar(line[index]))
            }
            index += 1
        }
        guard index < line.count, line[index] == tab else { return nil }
        index += 1
        let loggerStart = index
        while index < line.count, index < loggerStart + 10, line[index] != tab { index += 1 }
        return (level, String(decoding: UnsafeBufferPointer(rebasing: line[loggerStart..<index]), as: UTF8.self))
    }
}
