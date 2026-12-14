import AppKit
import Foundation

import Network
struct TelegramSettings {
    var port = "1443"
    var secret = ""
    var dataCenters = "2:149.154.167.220, 4:149.154.167.220"
    var fallback = true
    var http2 = true
    var verbose = false
}

@MainActor
final class TelegramProxy: NSObject {
    static let id = "com.tgwsproxy.app"
    static let configDirectory = Storage.support.appendingPathComponent("TgWsProxy", isDirectory: true)
    static let configFile = configDirectory.appendingPathComponent("config.json")

    private(set) var application: NSRunningApplication?
    private var tray: NSStatusItem?
    private var link: URL?
    var onOpenFailed: (() -> Void)?

    var running: Bool { application?.isTerminated == false }

    static func settings() throws -> TelegramSettings {
        let config = try readConfig()
        var values = TelegramSettings()
        values.port = (config["port"] as? Int).map(String.init) ?? values.port
        values.secret = config["secret"] as? String ?? ""
        values.dataCenters = (config["dc_ip"] as? [String])?.joined(separator: ", ") ?? values.dataCenters
        values.fallback = config["cfproxy"] as? Bool ?? true
        values.http2 = config["h2"] as? Bool ?? true
        values.verbose = config["verbose"] as? Bool ?? false
        return values
    }

    private static func readConfig() throws -> [String: Any] {
        guard Storage.files.fileExists(atPath: configFile.path) else { return [:] }
        let bytes = try Data(contentsOf: configFile)
        guard let config = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw AppError("Не удалось прочитать конфигурацию TG WS Proxy.")
        }
        return config
    }

    static func randomSecret() -> String {
        var random = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
    }

    private static func secretIsValid(_ secret: String) -> Bool {
        secret.utf8.count == 32 && secret.lowercased().utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func port(_ text: String) throws -> UInt16 {
        guard let port = UInt16(text), port >= 1024, port != 9880 else {
            throw AppError("Введите порт от 1024 до 65535. Порт 9880 используется для SOCKS.")
        }
        return port
    }

    static func save(_ values: TelegramSettings) throws {
        let port = try port(values.port)
        let secret = values.secret.isEmpty ? randomSecret() : values.secret.lowercased()
        guard secretIsValid(secret) else { throw AppError("Секрет должен содержать 32 шестнадцатеричных символа.") }
        let endpoints = values.dataCenters.split { $0 == "," || $0.isWhitespace }.map(String.init)
        for endpoint in endpoints {
            let pair = endpoint.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, let dc = Int(pair[0]), (1...99).contains(dc),
                  IPv4Address(String(pair[1])) != nil || IPv6Address(String(pair[1])) != nil else {
                throw AppError("Укажите центры данных в формате DC:IP.")
            }
        }
        var config = try readConfig()
        config["host"] = "127.0.0.1"
        config["port"] = Int(port)
        config["secret"] = secret
        config["dc_ip"] = endpoints
        config["cfproxy"] = values.fallback
        config["h2"] = values.http2
        config["verbose"] = values.verbose
        config["check_updates"] = false
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        try Storage.files.createDirectory(at: configDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try data.write(to: configFile, options: .atomic)
        try Storage.files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configFile.path)
    }

    func start() async throws {
        if running { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: Self.id).isEmpty else {
            throw AppError("Уже запущен другой экземпляр TG WS Proxy. Закройте его, чтобы запустить встроенный.")
        }
        if Product.telegram.installedTag == nil {
            throw AppError("Установите TG WS Proxy перед запуском.")
        }
        var values = try Self.settings()
        if values.secret.isEmpty { values.secret = Self.randomSecret() }
        let port = try Self.port(values.port)
        guard !isListening(port) else { throw AppError("Порт TG WS Proxy \(port) уже занят.") }
        try Self.save(values)
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        let process = try await NSWorkspace.shared.openApplication(at: Product.telegram.bundle, configuration: options)
        application = process
        do {
            for _ in 0..<50 {
                try Task.checkCancellation()
                if process.isTerminated { break }
                if isListening(port) {
                    var url = URLComponents()
                    url.scheme = "tg"
                    url.host = "proxy"
                    url.queryItems = [
                        .init(name: "server", value: "127.0.0.1"),
                        .init(name: "port", value: String(port)),
                        .init(name: "secret", value: "dd" + values.secret)
                    ]
                    link = url.url
                    showTray()
                    return
                }
                try await Task.sleep(nanoseconds: 160_000_000)
            }
            throw AppError("TG WS Proxy не открыл локальный порт. Проверьте его журнал.")
        } catch {
            try? await stop()
            throw error
        }
    }

    func stop() async throws {
        guard let process = application, !process.isTerminated else {
            clear()
            return
        }
        process.terminate()
        for _ in 0..<25 {
            if process.isTerminated { clear(); return }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        throw AppError("TG WS Proxy ещё завершает работу. Закройте его через значок в строке меню.")
    }

    func clear() {
        application = nil
        link = nil
        if let tray { NSStatusBar.system.removeStatusItem(tray) }
        tray = nil
    }

    func openLink() {
        guard running, let link, NSWorkspace.shared.open(link) else { onOpenFailed?(); return }
    }

    private func showTray() {
        guard tray == nil else { return }
        let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        icon.button?.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: "Открыть TG WS Proxy в Telegram")
        icon.button?.toolTip = "Подключить TG WS Proxy в Telegram"
        icon.button?.target = self
        icon.button?.action = #selector(clickTray)
        tray = icon
    }

    @objc private func clickTray() { openLink() }
}
