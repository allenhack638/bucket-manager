import Foundation

enum S3Key {
    /// RFC 3986 unreserved characters plus "/": everything else in an
    /// x-amz-copy-source path is percent-encoded so "+", "&" and "?" survive.
    static let copySourceAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
    )
    static let queryValueAllowed = copySourceAllowed.subtracting(CharacterSet(charactersIn: "/"))

    static func parentPrefix(of key: String) -> String {
        var value = key
        if value.hasSuffix("/") { value.removeLast() }
        guard let slash = value.range(of: "/", options: .backwards) else { return "" }
        return String(value[..<slash.upperBound])
    }

    static func safeLocalName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." { return "_" }
        return trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }

    /// The key with " (n)" before the extension of its last component, the
    /// same style downloads use: "a/report.pdf" -> "a/report (2).pdf".
    static func numbered(_ key: String, _ counter: Int) -> String {
        let folder = parentPrefix(of: key)
        let name = String(key.dropFirst(folder.count))
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        let numberedName = ext.isEmpty || stem.isEmpty
            ? "\(name) (\(counter))"
            : "\(stem) (\(counter)).\(ext)"
        return folder + numberedName
    }

    static func safeRelativePath(_ key: String) -> String {
        key.split(separator: "/", omittingEmptySubsequences: true)
            .map { safeLocalName(String($0)) }
            .joined(separator: "/")
    }
}
