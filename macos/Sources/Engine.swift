import Foundation

struct TargetResult: Codable, Identifiable {
    let target: String
    let milliseconds: Int?
    let status: String

    var id: String { target }
}

struct StrategyResult: Codable, Identifiable {
    let id: String
    var targets: [TargetResult] = []
    var error: String? = nil

    var passed: Int { targets.filter { $0.milliseconds != nil }.count }
    var latency: Int? {
        let times = targets.compactMap(\.milliseconds).sorted()
        guard !times.isEmpty else { return nil }
        return (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
    }
}

struct TestHistory: Codable {
    let tag: String
    let network: String
    let exclusions: [String]
    let ipset: IPSetMode?
    let date: Date
    let results: [StrategyResult]
}

enum Engine {
    static let targets = [
        "https://discord.com/", "https://gateway.discord.gg/", "https://cdn.discordapp.com/",
        "https://updates.discord.com/", "https://www.youtube.com/", "https://youtu.be/",
        "https://i.ytimg.com/", "https://redirector.googlevideo.com/", "http://www.youtube.com/"
    ]
    static let discordTargets = ["https://discord.com/", "https://gateway.discord.gg/", "https://updates.discord.com/"]

    static func rank(_ results: [StrategyResult]) -> [StrategyResult] {
        results.sorted {
            if ($0.error != nil) != ($1.error != nil) { return $0.error == nil }
            if $0.passed != $1.passed { return $0.passed > $1.passed }
            if $0.latency != $1.latency { return ($0.latency ?? .max) < ($1.latency ?? .max) }
            return $0.id < $1.id
        }
    }

    static func check(targets: [String]) async -> [TargetResult] {
        await withTaskGroup(of: (Int, TargetResult).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask { (index, await check(target: target)) }
            }
            var completed: [(Int, TargetResult)] = []
            for await result in group { completed.append(result) }
            return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private static func check(target: String) async -> TargetResult {
        let args = ["-q", "--ipv4", "--noproxy", "*",
            "--silent", "--head", "--output", "/dev/null", "--connect-timeout", "1.9", "--max-time", "2.35",
            "--write-out", "%{http_code} %{time_starttransfer}", target]
        let result = try? await Command.run("/usr/bin/curl", args, stdoutOnly: true)
        let fields = result?.output.split(separator: " ") ?? []
        if result?.status == 0, fields.count == 2, let code = Int(fields[0]), let seconds = Double(fields[1]),
           seconds.isFinite, seconds >= 0, seconds <= 3 {
            let passed = (100..<500).contains(code) && code != 407 && code != 451
            return .init(target: target, milliseconds: passed ? Int((seconds * 1000).rounded()) : nil,
                         status: "HTTP \(code)")
        }
        let error: String
        switch result?.status {
        case 5, 6: error = "Ошибка DNS"
        case 7: error = "Нет соединения"
        case 28: error = "Тайм-аут"
        case 35, 60: error = "Ошибка TLS"
        default: error = "Нет ответа"
        }
        return .init(target: target, milliseconds: nil, status: error)
    }
}
