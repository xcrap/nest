import Foundation
import NestLib

enum LogLineTests {
    static func runAll() -> (passed: Int, failed: Int) {
        var passed = 0, failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition { passed += 1 } else { failed += 1; print("  FAIL: \(message)") }
        }
        let esc = "\u{1B}"
        func caddy(_ level: String, _ logger: String, _ message: String = "message") -> String {
            "2026/12/23 14:10:57.418\t\(esc)[34m\(level)\(esc)[0m\t\(logger)\t\(message)"
        }

        // Terminal codes
        check(LogLine.plainText("plain ✓\ttext") == "plain ✓\ttext", "text without codes is unchanged")
        check(LogLine.plainText(caddy("INFO", "tls")) == "2026/12/23 14:10:57.418\tINFO\ttls\tmessage", "colour codes are removed")
        check(LogLine.plainText("\(esc)[1;38;5;208mé\(esc)[0m\(esc)[2K") == "é", "long colours and erase codes are removed around UTF-8")
        check(LogLine.plainText("\(esc)]8;;http://a.test\(esc)\\link\(esc)]8;;\u{07}!") == "link!", "links keep their text")
        check(LogLine.plainText("\(esc)(Ba\(esc)=b") == "ab", "character set and keypad codes are removed")
        check(LogLine.plainText("a\(esc)[31\nb\(esc)]0;title\nc") == "a\nb\nc", "a broken code never swallows a line break")

        // Severity
        check(LogLine.level(of: caddy("ERROR", "http.handlers.php")) == .error, "coloured Caddy error")
        check(LogLine.level(of: "2026/12/23 14:10:57.418\tWARN\tNo files matching") == .warning, "plain Caddy warning")
        check(LogLine.level(of: caddy("INFO", "http", "ERROR in the text")) == .info, "only the level field counts")
        check(LogLine.level(of: "2026-12-22T13:22:41Z ERR  error=\"context canceled\"") == .error, "cloudflared error")
        check(LogLine.level(of: "2026-12-22T23:34:30Z WRN Your version is outdated") == .warning, "cloudflared warning")
        check(LogLine.level(of: "2026-12-23 13:46:50 11351 [Warning] Aborted connection") == .warning, "MariaDB warning")
        check(LogLine.level(of: "2026-12-23 13:46:50 0 [ERROR] Can't start server") == .error, "MariaDB error")
        check(LogLine.level(of: "#0 /work/index.php(12): ERROR") == nil, "a stack trace states no level")
        check(LogLine.level(of: "") == nil, "an empty line states no level")

        // Routine
        for logger in ["tls", "tls.renew", "tls.cache.maintenance", "admin.api"] {
            check(LogLine.isRoutine(caddy("INFO", logger)), "\(logger) info is routine")
            check(!LogLine.isRoutine(caddy("WARN", logger)) && !LogLine.isRoutine(caddy("ERROR", logger)), "\(logger) problems are never routine")
        }
        for logger in ["http", "frankenphp", "tlsx", "admin", "http.handlers.php"] {
            check(!LogLine.isRoutine(caddy("INFO", logger)), "\(logger) is not routine")
        }
        check(!LogLine.isRoutine("Stack trace:") && !LogLine.isRoutine(""), "other text is not routine")
        return (passed, failed)
    }
}
