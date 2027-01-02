import Foundation

/// The manual lives only in the signed app. Never fall back to a user-installed copy.
enum AmberManual {
    static let name = "amber-manual"
    static let index = try? read("SKILL.md")

    static func read(_ path: String, root manualRoot: URL? = nil) throws -> String {
        guard path == "SKILL.md" || path.range(of: #"\Areferences/[a-z0-9-]+\.md\z"#, options: .regularExpression) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let root: URL
        if let manualRoot {
            root = manualRoot.resolvingSymlinksInPath()
        } else if let resources = Bundle.main.resourceURL {
            root = resources.resolvingSymlinksInPath().appendingPathComponent(name, isDirectory: true)
        } else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let file = root.appendingPathComponent(path)
        guard file.resolvingSymlinksInPath().path == file.path else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try String(contentsOf: file, encoding: .utf8)
    }
}
