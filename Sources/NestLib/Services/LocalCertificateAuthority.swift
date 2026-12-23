import Foundation

/// Finds the root certificate FrankenPHP actually signs `.test` sites with.
///
/// Caddy keeps its authority under `$XDG_DATA_HOME/caddy`. Homebrew's service sets that variable,
/// so the service and a FrankenPHP started by hand create two different authorities, and trusting
/// the wrong one still leaves browsers rejecting every site.
public struct LocalCertificateAuthority: Equatable {
    public enum Source: Equatable {
        /// The certificate file FrankenPHP uses.
        case file(String)
        /// FrankenPHP is running with a certificate stored somewhere Nest does not know.
        case running(pem: String)
        /// No certificate exists yet; it will be created at this path.
        case missing(String)
    }

    public let source: Source

    static let rootInDataDirectory = "caddy/pki/authorities/local/root.crt"

    public static let servicePlists = [
        "\(NSHomeDirectory())/Library/LaunchAgents/sh.brew.frankenphp.plist",
        "\(NSHomeDirectory())/Library/LaunchAgents/homebrew.mxcl.frankenphp.plist",
        "/opt/homebrew/opt/frankenphp/sh.brew.frankenphp.plist",
        "/opt/homebrew/opt/frankenphp/homebrew.mxcl.frankenphp.plist"
    ]

    /// Where Caddy keeps its data when `XDG_DATA_HOME` is not set.
    static func defaultRootPath(home: String = NSHomeDirectory()) -> String {
        "\(home)/Library/Application Support/Caddy/pki/authorities/local/root.crt"
    }

    /// The root path the Homebrew service uses, read from the first service definition found.
    public static func serviceRootPath(plists: [String] = servicePlists, home: String = NSHomeDirectory()) -> String {
        for path in plists {
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { continue }
            guard let dataHome = (plist["EnvironmentVariables"] as? [String: String])?["XDG_DATA_HOME"], !dataHome.isEmpty else {
                return defaultRootPath(home: home)
            }
            return (dataHome as NSString).appendingPathComponent(rootInDataDirectory)
        }
        return "/opt/homebrew/var/lib/\(rootInDataDirectory)"
    }

    /// The running FrankenPHP's own answer wins. Without one, only the service's file counts:
    /// a certificate left by another Caddy says nothing about the sites Nest serves.
    public static func locate(runningPEM: String?, servicePath: String, otherPaths: [String],
                              read: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }) -> LocalCertificateAuthority {
        if let runningPEM, let running = certificateBody(runningPEM) {
            let match = ([servicePath] + otherPaths).first { read($0).flatMap(certificateBody) == running }
            return LocalCertificateAuthority(source: match.map(Source.file) ?? .running(pem: runningPEM))
        }
        return LocalCertificateAuthority(source: read(servicePath) == nil ? .missing(servicePath) : .file(servicePath))
    }

    public static func current() -> LocalCertificateAuthority {
        locate(runningPEM: runningRootPEM(), servicePath: serviceRootPath(), otherPaths: [defaultRootPath()])
    }

    /// Reads `root_certificate` from Caddy's admin response for its local authority.
    public static func rootPEM(fromAdminResponse data: Data) -> String? {
        struct Authority: Decodable { let root_certificate: String? }
        guard let pem = try? JSONDecoder().decode(Authority.self, from: data).root_certificate,
              certificateBody(pem) != nil else { return nil }
        return pem
    }

    private static func runningRootPEM() -> String? {
        let result = SystemProcess.capture("/usr/bin/curl", arguments: [
            "-q", "--silent", "--fail", "--ipv4", "--noproxy", "*", "--max-time", "2", "http://localhost:2019/pki/ca/local"
        ], timeout: 3)
        return result.status == 0 ? rootPEM(fromAdminResponse: Data(result.output.utf8)) : nil
    }

    /// The Base64 body of the first certificate, so files that differ only in line endings match.
    static func certificateBody(_ pem: String) -> String? {
        guard let start = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<pem.endIndex) else { return nil }
        let body = pem[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        return body.isEmpty ? nil : String(body)
    }
}
