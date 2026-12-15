import Foundation

public struct OpenWithApp: Equatable, Sendable {
    public let url: URL
    public let name: String
    public let isDefault: Bool
    public let displayTitle: String

    public init(url: URL, name: String, isDefault: Bool, displayTitle: String) {
        self.url = url
        self.name = name
        self.isDefault = isDefault
        self.displayTitle = displayTitle
    }
}

public enum OpenWith {
    /// Returns a Finder-style ordered list of applications that can open all of the selected files.
    /// - The shared default application (when all files have the same default) is placed first with " (default)".
    /// - Remaining applications are sorted alphabetically by display name.
    /// - Duplicate paths are removed; distinct apps with the same name are disambiguated by version or parent folder.
    public static func orderedApps(
        candidatesByFile: [[URL]],
        defaultAppByFile: [URL?],
        nameForApp: (URL) -> String = { $0.deletingPathExtension().lastPathComponent },
        versionForApp: (URL) -> String? = { _ in nil }
    ) -> [OpenWithApp] {
        guard !candidatesByFile.isEmpty else { return [] }

        func canonicalPath(_ url: URL) -> String {
            url.standardizedFileURL.path
        }

        var canonicalURLByPath: [String: URL] = [:]
        var commonPaths: Set<String>? = nil

        for (index, candidates) in candidatesByFile.enumerated() {
            var filePaths = Set<String>()
            for url in candidates {
                let path = canonicalPath(url)
                filePaths.insert(path)
                if canonicalURLByPath[path] == nil {
                    canonicalURLByPath[path] = url.standardizedFileURL
                }
            }
            if index < defaultAppByFile.count, let defaultURL = defaultAppByFile[index] {
                let path = canonicalPath(defaultURL)
                filePaths.insert(path)
                if canonicalURLByPath[path] == nil {
                    canonicalURLByPath[path] = defaultURL.standardizedFileURL
                }
            }
            if let existing = commonPaths {
                commonPaths = existing.intersection(filePaths)
            } else {
                commonPaths = filePaths
            }
        }

        guard let paths = commonPaths, !paths.isEmpty else { return [] }

        let sharedDefaultPath: String? = {
            guard defaultAppByFile.count == candidatesByFile.count else { return nil }
            let defaultPaths = defaultAppByFile.map { $0.map(canonicalPath) }
            guard let first = defaultPaths.first, let firstPath = first else { return nil }
            return defaultPaths.allSatisfy { $0 == firstPath } ? firstPath : nil
        }()

        struct RawApp {
            let url: URL
            let path: String
            let name: String
            let version: String?
            let isDefault: Bool
        }

        let rawApps: [RawApp] = paths.compactMap { path in
            guard let url = canonicalURLByPath[path] else { return nil }
            let rawName = nameForApp(url).trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? url.deletingPathExtension().lastPathComponent : rawName
            let version = versionForApp(url)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return RawApp(
                url: url,
                path: path,
                name: name,
                version: (version?.isEmpty == false) ? version : nil,
                isDefault: path == sharedDefaultPath
            )
        }

        var nameCounts: [String: Int] = [:]
        for app in rawApps {
            nameCounts[app.name.lowercased(), default: 0] += 1
        }

        let sorted = rawApps.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            if let lv = lhs.version, let rv = rhs.version, lv != rv {
                return lv.localizedStandardCompare(rv) == .orderedDescending
            }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }

        return sorted.map { app in
            var title = app.name
            if (nameCounts[app.name.lowercased()] ?? 0) > 1 {
                if let version = app.version {
                    title += " (\(version))"
                } else {
                    let parent = app.url.deletingLastPathComponent().lastPathComponent
                    if !parent.isEmpty && parent != "/" {
                        title += " (\(parent))"
                    }
                }
            }
            if app.isDefault {
                title += " (default)"
            }
            return OpenWithApp(url: app.url, name: app.name, isDefault: app.isDefault, displayTitle: title)
        }
    }
}
