import Foundation

public struct DiffRow: Equatable, Sendable {
    public let before: String?
    public let after: String?
    public let beforeNumber: Int?
    public let afterNumber: Int?
    public var differentEnding = false
    // Swift String equality folds canonically equivalent Unicode. Git and
    // AppKit ranges must retain the actual bytes of each version.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.beforeNumber == rhs.beforeNumber && lhs.afterNumber == rhs.afterNumber
            && lhs.differentEnding == rhs.differentEnding
            && identical(lhs.before, rhs.before) && identical(lhs.after, rhs.after)
    }

    private static func identical(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.utf8.elementsEqual(b.utf8)
    }

    public var changed: Bool { contentChanged || differentEnding }
    public var contentChanged: Bool {
        guard let before, let after else { return before != after }
        return !Self.comparableContent(before).utf8.elementsEqual(Self.comparableContent(after).utf8)
    }
    public var lineEndingChanged: Bool {
        guard let before, let after else { return false }
        return before.hasSuffix("\r") != after.hasSuffix("\r") && !contentChanged
    }
    static func comparableContent(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }
}
