import Foundation

/// Global secret redaction utility enforcing Security Boundary SB-01.
/// Zero `try!` usage (RELEASE-P3-01) and comprehensive coverage of keys, cookies, headers, and URL credentials (F-P2-003).
public enum SecretRedactor {
    private static let quotedKeyValueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)\b(password|passwd|pwd|uuid|secret|client[-_]?secret|x-api-key|x-auth-token|api[-_]?key|access[-_]?token|refresh[-_]?token|id[-_]?token|token|authorization|bearer|auth|cookie|set[-_]?cookie|private[-_]?key|ageSecretKey)\b(\s*[:=]\s*)(["'])(?:\\.|(?!\3).)*\3"#,
        options: []
    )

    private static let headerLineSecretRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?im)^(\s*(?:authorization|x-api-key|x-auth-token|cookie|set-cookie|password|passwd|client[-_]?secret|private[-_]?key)\s*:\s*)(.+)$"#,
        options: []
    )

    private static let keyValueRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)\b(password|passwd|pwd|uuid|secret|client[-_]?secret|x-api-key|x-auth-token|api[-_]?key|access[-_]?token|refresh[-_]?token|id[-_]?token|token|authorization|bearer|auth|private[-_]?key|ageSecretKey)\b(\s*[:=]\s*)([^"'\s,;}\]\n]+)"#,
        options: []
    )

    private static let bareJWTRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        options: []
    )

    private static let cookieRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?im)\b(cookie|set-cookie)\b\s*[:=]\s*[^\r\n;]+"#,
        options: []
    )

    private static let authorizationRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?im)\b(authorization)\b\s*[:=]\s*(Basic|Bearer)\s+[^\r\n;]+"#,
        options: []
    )

    private static let bearerHeaderRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{6,}"#,
        options: []
    )

    private static let queryParamRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)([?&](?:token|key|api_key|apikey|access_token|secret|password|auth|sig)=)([^&\s"']+)"#,
        options: []
    )

    private static let urlAuthRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i)([a-z][a-z0-9+.-]*://)([^:@/\s]+):([^@/\s]+)@"#,
        options: []
    )

    public static func redact(_ input: String) -> String {
        var output = input
        if let regex = quotedKeyValueRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1$2$3<REDACTED>$3")
        }
        if let regex = headerLineSecretRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1<REDACTED>")
        }
        if let regex = authorizationRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1: <REDACTED>")
        }
        if let regex = keyValueRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1$2<REDACTED>")
        }
        if let regex = cookieRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1: <REDACTED>")
        }
        if let regex = bearerHeaderRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1 <REDACTED>")
        }
        if let regex = bareJWTRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "<REDACTED_JWT>")
        }
        if let regex = queryParamRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1<REDACTED>")
        }
        if let regex = urlAuthRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: "$1<REDACTED>:<REDACTED>@")
        }
        return output
    }
}
