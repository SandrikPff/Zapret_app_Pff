import Darwin
import Foundation

@main
struct Smoke {
    @MainActor
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run() async throws {
        let mode = CommandLine.arguments[2]
        if mode != "--upstream" {
            let temporary = try Storage.temporaryDirectory()
            defer { Storage.remove(temporary) }
            let image = URL(fileURLWithPath: CommandLine.arguments[1])
            try await Releases.withImage(image, in: temporary) { mount in
                try await Releases.copyBundle(from: mount, to: temporary.appendingPathComponent("Verified.app"), id: appID)
            }
            print("Verified the DMG, bundle signature and both executable architectures.")
        }
        if mode == "--image" { return }

        func expect(_ success: Bool, _ message: String) throws {
            if !success { throw AppError(message) }
        }

        try expect(Releases.isNewer("macos-v1.10.0", than: "macos-v1.2.0", for: .application),
                   "macOS version ordering")
        try expect(!Releases.isNewer("macos-v1.2.0", than: "macos-v1.2.0", for: .application),
                   "Do not reinstall the same version")
        let path = try Releases.macEngineEntry("release-with-new-name/bin/macos-universal/tpws\nother/linux-x64/tpws\n")
        try expect(path == "release-with-new-name/bin/macos-universal/tpws", "Find tpws in renamed root")
        try expect((try? Releases.macEngineEntry("../macos/tpws")) == nil, "Reject traversing archive path")
        try expect((try? Releases.macEngineEntry("one/linux-x64/tpws")) == nil, "Reject Linux executable")
        try expect((try? Releases.macEngineEntry("one/mac1/tpws\none/mac2/tpws")) == nil, "Reject ambiguous candidates")
        var proxies: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "corp.example", "SOCKSEnable": 0]
        let original = SocksFields(proxies)
        SocksFields(port: 9880).apply(to: &proxies)
        try expect(SocksFields(proxies) == SocksFields(port: 9880), "Write only the SOCKS fields")
        original.apply(to: &proxies)
        try expect(proxies["HTTPProxy"] as? String == "corp.example" && SocksFields(proxies) == original,
                   "Restore exactly the original SOCKS fields")
        let a = StrategyResult(id: "a", targets: [.init(target: "target 1", milliseconds: 220, status: "")])
        let b = StrategyResult(id: "b", targets: [.init(target: "target 1", milliseconds: 280, status: ""),
                                                .init(target: "target 2", milliseconds: 270, status: "")])
        let c = StrategyResult(id: "c", targets: [.init(target: "target 1", milliseconds: 140, status: ""),
                                                .init(target: "target 2", milliseconds: 130, status: "")])
        try expect(Engine.rank([a, b, c]).map(\.id) == ["c", "b", "a"], "Sort by reachability and latency")

        let release = try await Releases.latest(.engine)
        try await Releases.installEngine(release)
        try expect(Product.engine.installedTag == release.tag, "Install the official universal tpws")
        for strategy in Strategy.all {
            let engine = try RunningEngine(executable: Product.engine.executable, strategy: strategy,
                                           exclusions: ["example.org"])
            defer { engine.stop() }
            do { try await engine.ready() }
            catch {
                if let log = try? String(contentsOf: Storage.log, encoding: .utf8) { print(log.suffix(3000)) }
                throw AppError("Cannot launch \(strategy.title): \(error.localizedDescription)")
            }
        }
        let engine = try RunningEngine(executable: Product.engine.executable, strategy: Strategy.all[0], exclusions: [])
        defer { engine.stop() }
        try await engine.ready()
        try await checkSocks(port: engine.port, option: "--socks5", label: "tpws")
        let port = try unusedPort()
        let relay = try SocksRelay(backendPort: engine.port, port: port)
        defer { relay.stop() }
        try await relay.start()
        try expect(isListening(port), "Relay must listen on its requested loopback port")
        try await checkSocks(port: port, option: "--socks5-hostname", label: "SOCKS5 with app DNS")
        try await checkSocks(port: port, option: "--socks4a", label: "SOCKS4a with app DNS")
        print("Official tpws \(release.tag), \(Strategy.all.count) profiles and HTTPS through SOCKS passed.")

        let telegram = try await Releases.latest(.telegram)
        try await Releases.installTelegram(telegram)
        try expect(Product.telegram.installedTag == telegram.tag, "Install official universal Telegram bundle")
        print("Installed Flowseal TG WS Proxy \(telegram.tag).")
    }

    private static func checkSocks(port: UInt16, option: String, label: String) async throws {
        let result = try await Command.run("/usr/bin/curl", [
            "-q", "--noproxy", "", option, "127.0.0.1:\(port)",
            "--verbose", "--head", "--fail", "--connect-timeout", "6", "--max-time", "10",
            "https://api.github.com/"
        ])
        guard result.status == 0 else {
            let log = (try? String(contentsOf: Storage.log, encoding: .utf8)) ?? ""
            throw AppError("\(label) HTTPS check failed with curl \(result.status). \(result.output)\n\(log.suffix(4800))")
        }
    }
}
