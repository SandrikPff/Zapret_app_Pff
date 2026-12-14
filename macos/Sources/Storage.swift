import Darwin
import Foundation

let appName = "Zapret_app_Pff"
let appID = "com.sandrikpff.zapret-app-pff"
let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
let loginItemID = appID + ".login"

struct AppError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

enum Storage {
    static let files = FileManager.default
    static let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    static let directory: URL = {
        #if ZAPRET_TEST
        if let location = ProcessInfo.processInfo.environment["ZAPRET_SMOKE_HOME"] {
            return URL(fileURLWithPath: location, isDirectory: true)
        }
        #endif
        return support.appendingPathComponent(appName, isDirectory: true)
    }()
    static let prefs = directory.appendingPathComponent("settings.json")
    static let proxySnapshot = directory.appendingPathComponent("system-proxy.json")
    static let log = directory.appendingPathComponent("pilot.log")

    static func prepare() throws {
        try files.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    static func temporaryDirectory() throws -> URL {
        let url = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func read<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    static func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try prepare()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    static func remove(_ path: URL) {
        try? files.removeItem(at: path)
    }

    // Install an already validated item on the same volume. Keep the prior item if the move fails.
    static func replace(_ destination: URL, with staged: URL) throws -> URL? {
        let backup = destination.deletingLastPathComponent()
            .appendingPathComponent(".previous-" + UUID().uuidString)
        let hadPrior = files.fileExists(atPath: destination.path)
        if hadPrior {
            try files.moveItem(at: destination, to: backup)
        }
        do {
            try files.moveItem(at: staged, to: destination)
        } catch {
            if hadPrior {
                try files.moveItem(at: backup, to: destination)
            }
            throw error
        }
        return hadPrior ? backup : nil
    }
}

struct Preferences: Codable {
    var light = false
    var hue = 0.982
    var saturation = 0.722
    var brightness = 1.0
    var testAtLaunch = true
    var connectAtLaunch = false
    var autoUpdateEngine = true
    var autoUpdateApp = true
    var autoUpdateTelegram = true
    var hideUpdateNotices = false
    var recoverConnection = true
    var useSystemProxy = true
    var networkServiceID = ""
    var excludedDomains = ""
    var telegramAtLaunch = false
}

struct CommandResult {
    let status: Int32
    let data: Data

    var output: String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum Command {
    static func run(_ executable: String, _ arguments: [String], stdoutOnly: Bool = false) async throws -> CommandResult {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = stdoutOnly ? FileHandle.nullDevice : pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return CommandResult(status: process.terminationStatus, data: data)
        }.value
    }

    static func checked(_ executable: String, _ arguments: [String], description: String) async throws {
        let result = try await run(executable, arguments)
        guard result.status == 0 else {
            throw AppError("\(description) (код \(result.status)). \(result.output.prefix(300))")
        }
    }
}

func loopbackAddress(port: UInt16) -> sockaddr_in {
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
    return address
}

func withAddress<Result>(_ address: inout sockaddr_in, _ work: (UnsafePointer<sockaddr>, socklen_t) -> Result) -> Result {
    withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            work($0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
}

func unusedPort() throws -> UInt16 {
    let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard socketFD >= 0 else { throw AppError("Не удалось создать локальный сокет.") }
    defer { close(socketFD) }
    var address = loopbackAddress(port: 0)
    guard withAddress(&address, { bind(socketFD, $0, $1) }) == 0 else {
        throw AppError("Не удалось выбрать локальный порт.")
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let result = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socketFD, $0, &length) }
    }
    guard result == 0 else { throw AppError("Не удалось прочитать локальный порт.") }
    return UInt16(bigEndian: address.sin_port)
}

func isListening(_ port: UInt16) -> Bool {
    let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard socketFD >= 0 else { return false }
    defer { close(socketFD) }
    var address = loopbackAddress(port: port)
    return withAddress(&address) { connect(socketFD, $0, $1) } == 0
}

func checkedDomains(_ text: String) throws -> [String] {
    try text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map { token in
        let host = token.lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count > 1, labels.allSatisfy({ label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { throw AppError("Некорректный домен \(token).") }
        return host
    }
}
