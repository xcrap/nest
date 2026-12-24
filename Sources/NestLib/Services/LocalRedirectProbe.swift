import Foundation

/// Verifies that ports 80/443 reach Nest's own Caddy, not merely any local web server
/// (Valet's nginx, macOS Apache or a container can also answer on those ports).
public enum LocalRedirectProbe {
    /// Nest renders `localhost { tls internal; respond 204 }`, so HTTPS answers exactly 204.
    /// Plain HTTP is redirected to HTTPS by Caddy, which identifies itself in `Server`.
    /// Both probes force IPv4: the PF rules redirect `inet` only and `.test` resolves to 127.0.0.1,
    /// while curl would try `::1` first and could reach another server listening on `[::]:443`.
    public static func isRedirectReachingCaddy() -> Bool {
        let https = SystemProcess.capture("/usr/bin/curl", arguments: [
            "-q", "--silent", "--ipv4", "--noproxy", "*", "--insecure", "--output", "/dev/null",
            "--write-out", "%{http_code}", "--max-time", "2", "https://localhost:443/"
        ], timeout: 4)
        guard https.status == 0, https.output.trimmingCharacters(in: .whitespacesAndNewlines) == "204" else { return false }

        let http = SystemProcess.capture("/usr/bin/curl", arguments: [
            "-q", "--silent", "--ipv4", "--noproxy", "*", "--output", "/dev/null", "--dump-header", "-", "--max-time", "2", "http://localhost:80/"
        ], timeout: 4)
        guard http.status == 0 else { return false }
        return isCaddyResponse(headers: http.output)
    }

    /// Caddy binds its `localhost:2019` admin endpoint to 127.0.0.1, so ask there and never `::1`.
    public static func isCaddyAdminReachable() -> Bool { caddyAdminState() == true }

    /// nil when a busy Mac gave no answer in time, which says nothing about whether Caddy runs.
    public static func caddyAdminState() -> Bool? {
        adminState(curlStatus: SystemProcess.capture("/usr/bin/curl", arguments: [
            "-q", "--silent", "--fail", "--ipv4", "--noproxy", "*", "--max-time", "2", "--output", "/dev/null", "http://localhost:2019/config/"
        ], timeout: 3).status)
    }

    /// 28 is curl's own timeout; 124 and negative values mean that curl was stopped or never ran.
    public static func adminState(curlStatus: Int32) -> Bool? {
        switch curlStatus {
        case 0: return true
        case 28, 124, ..<0: return nil
        default: return false
        }
    }

    public static func isCaddyResponse(headers: String) -> Bool {
        let lines = headers.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let statusLine = lines.first, statusLine.hasPrefix("HTTP/") else { return false }
        let fields = Dictionary(
            lines.dropFirst().compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            },
            uniquingKeysWith: { first, _ in first }
        )
        if fields["server"]?.localizedCaseInsensitiveContains("caddy") == true { return true }
        let status = statusLine.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
        return (300..<400).contains(status) && fields["location"]?.hasPrefix("https://localhost") == true
    }
}
