import Foundation

@main
struct Smoke {
    @MainActor
    static func main() async throws {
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
        let port = try unusedPort()
        let relay = try SocksRelay(backendPort: engine.port, port: port)
        defer { relay.stop() }
        try await relay.start()
        let tests = await Engine.check(port: port, targets: ["https://example.com/"])
        try expect(tests.first?.milliseconds != nil, "HTTPS must work through the loopback SOCKS relay: \(tests)")
        print("Official tpws \(release.tag), \(Strategy.all.count) profiles and HTTPS through SOCKS passed.")

        let appTemporary = try Storage.temporaryDirectory()
        defer { Storage.remove(appTemporary) }
        let image = URL(fileURLWithPath: CommandLine.arguments[1])
        try await Releases.withImage(image, in: appTemporary) { mount in
            try await Releases.copyBundle(from: mount, to: appTemporary.appendingPathComponent("Verified.app"), id: appID)
        }
        let telegram = try await Releases.latest(.telegram)
        try await Releases.installTelegram(telegram)
        try expect(Product.telegram.installedTag == telegram.tag, "Install official universal Telegram bundle")
        print("Verified the DMG and installed Flowseal TG WS Proxy \(telegram.tag).")
    }
}
