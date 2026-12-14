import Darwin
import Foundation

struct Strategy: Identifiable, Equatable {
    let id: String
    let title: String

    static func validID(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        return value.utf8.count <= 80 && parts.first == "general" && parts.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        }
    }
}

enum IPSetMode: String, Codable, CaseIterable, Identifiable {
    case none, loaded, any

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "По спискам доменов"
        case .loaded: return "По спискам доменов и IP"
        case .any: return "По всем IP"
        }
    }
}

struct FlowsealPackage {
    static let maxArchiveSize = 12 * 1024 * 1024
    static let lists = [
        "list-general.txt", "list-general-user.txt", "list-google.txt", "list-exclude.txt",
        "list-exclude-user.txt", "ipset-all.txt", "ipset-exclude.txt", "ipset-exclude-user.txt"
    ]

    let root: URL

    var executable: URL { root.appendingPathComponent("bin/utunws") }

    func strategies() throws -> [Strategy] {
        let text = try String(contentsOf: root.appendingPathComponent("strategies.tsv"), encoding: .utf8)
        let rows = try text.split(whereSeparator: \.isNewline).map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2, Strategy.validID(String(fields[0])), !fields[1].isEmpty,
                  fields[1].utf8.count <= 120 else { throw AppError("Некорректный список стратегий Flowseal.") }
            let strategy = Strategy(id: String(fields[0]), title: String(fields[1]))
            let profile = root.appendingPathComponent("strategies/\(strategy.id).conf.in")
            guard Storage.files.isReadableFile(atPath: profile.path) else {
                throw AppError("В архиве отсутствует стратегия \(strategy.title).")
            }
            return strategy
        }
        guard !rows.isEmpty, rows.count <= 64, Set(rows.map(\.id)).count == rows.count else {
            throw AppError("В архиве Flowseal повреждён список стратегий.")
        }
        return rows
    }

    // Only the engine and its data files cross the boundary from an official archive.
    static func members(_ listing: String) throws -> [(entry: String, relative: String)] {
        let suffix = "/Contents/Resources/Payload/bin/utunws"
        let paths = listing.split(whereSeparator: \.isNewline).map(String.init)
        let engines = paths.filter { $0.hasSuffix(suffix) }
        guard engines.count == 1, let engine = engines.first else {
            throw AppError("В архиве Flowseal не найден utunws для macOS.")
        }
        let prefix = String(engine.dropLast("bin/utunws".count))
        var seen = Set<String>()
        var result: [(String, String)] = []
        for entry in paths where entry.hasPrefix(prefix) && !entry.hasSuffix("/") {
            let relative = String(entry.dropFirst(prefix.count))
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let allowed = relative == "strategies.tsv" || relative == "ipset-none.txt" || relative == "ipset-any.txt"
                || relative == "bin/utunws"
                || parts.count == 2 && (
                    parts[0] == "bin" && parts[1].hasSuffix(".bin")
                    || parts[0] == "strategies" && parts[1].hasSuffix(".conf.in")
                    || parts[0] == "default-lists" && lists.contains(parts[1])
                )
            guard allowed else { continue }
            // tar -xO reads a single entry to stdout and never materializes archive paths or links.
            let entryParts = entry.split(separator: "/", omittingEmptySubsequences: false)
            guard entryParts.allSatisfy({ part in
                !part.isEmpty && part != "." && part != ".." && !part.hasPrefix("-")
                    && !part.contains("\\") && !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            }), parts.allSatisfy({ part in
                part.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                    || (97...122).contains($0) || [45, 46, 95].contains($0) }
            }), seen.insert(relative).inserted else { throw AppError("Некорректный путь в архиве Flowseal.") }
            result.append((entry, relative))
        }
        guard ["bin/utunws", "strategies.tsv", "ipset-none.txt", "ipset-any.txt"].allSatisfy(seen.contains),
              lists.allSatisfy({ seen.contains("default-lists/" + $0) }), result.count <= 128 else {
            throw AppError("Релиз Flowseal содержит неполный пакет macOS.")
        }
        return result
    }

    static func unpack(_ archive: URL, to root: URL) async throws -> FlowsealPackage {
        let listed = try await Command.run("/usr/bin/tar", ["-tf", archive.path], stdoutOnly: true)
        guard listed.status == 0 else { throw AppError("Не удалось прочитать архив Flowseal.") }
        let entries = try members(listed.output)
        try Storage.files.createDirectory(at: root, withIntermediateDirectories: false)
        // Read entries in small batches to keep startup quick without unbounded subprocesses.
        for start in stride(from: 0, to: entries.count, by: 6) {
            let batch = entries[start..<min(start + 6, entries.count)]
            for item in batch {
                let folder = root.appendingPathComponent(item.relative).deletingLastPathComponent()
                try Storage.files.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for item in batch {
                    group.addTask {
                        let data = try await Command.run("/usr/bin/tar",
                            ["-xOf", archive.path, "--", item.entry], stdoutOnly: true)
                        guard data.status == 0, data.data.count <= maxArchiveSize else {
                            throw AppError("Не удалось прочитать \(item.relative) из пакета Flowseal.")
                        }
                        try data.data.write(to: root.appendingPathComponent(item.relative))
                    }
                }
                try await group.waitForAll()
            }
        }
        let package = FlowsealPackage(root: root)
        guard Releases.isUniversalMachO(try Data(contentsOf: package.executable, options: .mappedIfSafe)) else {
            throw AppError("В архиве Flowseal требуется utunws для Apple Silicon и Intel.")
        }
        if geteuid() == 0 {
            try Storage.files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            for entry in entries {
                let file = root.appendingPathComponent(entry.relative)
                try Storage.files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.deletingLastPathComponent().path)
                try Storage.files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            }
        }
        try Storage.files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: package.executable.path)
        _ = try package.strategies()
        return package
    }

    func configuration(for strategy: Strategy, mode: IPSetMode, exclusions: [String], in staging: URL) throws -> URL {
        guard Strategy.validID(strategy.id) else { throw AppError("Неизвестная стратегия Flowseal.") }
        let listsRoot = staging.appendingPathComponent("lists", isDirectory: true)
        try Storage.files.copyItem(at: root.appendingPathComponent("default-lists"), to: listsRoot)
        if !exclusions.isEmpty {
            let file = listsRoot.appendingPathComponent("list-exclude-user.txt")
            let previous = try String(contentsOf: file, encoding: .utf8)
            try (previous + "\n" + exclusions.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        if geteuid() == 0 {
            try Storage.files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: listsRoot.path)
            for name in Self.lists {
                try Storage.files.setAttributes([.posixPermissions: 0o644],
                    ofItemAtPath: listsRoot.appendingPathComponent(name).path)
            }
        }
        let ipSet: URL
        switch mode {
        case .none: ipSet = root.appendingPathComponent("ipset-none.txt")
        case .loaded: ipSet = listsRoot.appendingPathComponent("ipset-all.txt")
        case .any: ipSet = root.appendingPathComponent("ipset-any.txt")
        }
        let template = root.appendingPathComponent("strategies/\(strategy.id).conf.in")
        let config = try String(contentsOf: template, encoding: .utf8)
            .replacingOccurrences(of: "@BASE@", with: root.path)
            .replacingOccurrences(of: "@LISTS@", with: listsRoot.path)
            .replacingOccurrences(of: "@IPSET@", with: ipSet.path)
        let output = staging.appendingPathComponent("profile.conf")
        try config.write(to: output, atomically: true, encoding: .utf8)
        return output
    }
}
