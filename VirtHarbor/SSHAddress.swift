import Darwin
import Foundation

public enum SSHAddress {
    public static func isIPv4(_ value: String) -> Bool {
        guard !value.utf8.contains(0) else { return false }
        var address = in_addr()
        return inet_pton(AF_INET, value, &address) == 1
    }

    public static func isUser(_ value: String) -> Bool {
        guard let first = value.utf8.first, first == 95 || isAlphanumeric(first) else {
            return false
        }
        return value.utf8.allSatisfy { isAlphanumeric($0) || [45, 46, 95].contains($0) }
    }

    /// Validates a DNS name, SSH host alias, or IP literal and removes IPv6 brackets.
    public static func host(_ value: String) -> String? {
        guard !value.utf8.contains(0) else { return nil }
        let bracketed = value.hasPrefix("[") && value.hasSuffix("]")
        let name = bracketed ? String(value.dropFirst().dropLast()) : value
        var address = in6_addr()
        if inet_pton(AF_INET6, name, &address) == 1 { return name }
        guard !bracketed, let first = name.utf8.first,
              first == 95 || isAlphanumeric(first),
              name.utf8.allSatisfy({ isAlphanumeric($0) || [45, 46, 95].contains($0) })
        else { return nil }
        return name
    }

    public static func isPort(_ value: Int) -> Bool { (1...65535).contains(value) }

    public static func hostWithBrackets(_ host: String) -> String {
        host.contains(":") ? "[\(host)]" : host
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
