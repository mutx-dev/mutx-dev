import Foundation

package struct DiffLine: Sendable, Equatable {
    package enum Style: Sendable { case context, added, removed, hunk, conflict }
    package let before: Int?
    package let after: Int?
    package let style: Style
    package let text: String
}

extension Patch {
    static func parse(_ text: String, limit: Int, incoming: String?) -> [DiffLine] {
        var before: Int?
        var after: Int?
        var lines = [DiffLine]()
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").split(
            separator: "\n", maxSplits: limit + 16, omittingEmptySubsequences: false)
        {
            if lines.count >= limit { break }
            if line.hasPrefix("@@ ") {
                let parts = line.split(separator: " ", maxSplits: 4)
                guard parts.count >= 4 else { continue }
                before = Int(parts[1].dropFirst().prefix(while: \.isNumber))
                after = Int(parts[2].dropFirst().prefix(while: \.isNumber))
                lines.append(DiffLine(before: nil, after: nil, style: .hunk, text: String(line)))
                continue
            }
            guard let old = before, let new = after, let marker = line.first else { continue }
            let content = String(line.dropFirst()).replacingOccurrences(of: "\r", with: "")
            switch marker {
            case "+":
                let boundary = incoming.flatMap { conflictLabel(content, incoming: $0) }
                lines.append(
                    DiffLine(
                        before: nil, after: new, style: boundary != nil ? .conflict : .added,
                        text: boundary ?? content))
                after = new + 1
            case "-":
                lines.append(DiffLine(before: old, after: nil, style: .removed, text: content))
                before = old + 1
            case " ":
                lines.append(DiffLine(before: old, after: new, style: .context, text: content))
                before = old + 1
                after = new + 1
            case "\\":
                lines.append(DiffLine(before: nil, after: nil, style: .hunk, text: content))
            default: continue
            }
        }
        return lines
    }

    private static func conflictLabel(_ text: String, incoming: String) -> String? {
        // Git names the temporary merge tips by object ID. Label the sides in
        // the reader while preserving the original diff in Patch.text.
        if text == "=======" { return text }
        let label: String
        switch text.prefix(8) {
        case "<<<<<<< ": label = "Earlier combination"
        case "||||||| ": label = "Common ancestor"
        case ">>>>>>> ": label = incoming
        default: return nil
        }
        let id = String(text.dropFirst(8).prefix(while: \.isHexDigit))
        guard (7...64).contains(id.count) else { return text }
        return "\(text.prefix(8))\(label) · \(id.shortHash)"
    }
}
