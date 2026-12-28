import Darwin
import Foundation

@main
struct Smoke {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    private static func run() async throws {
        func expect(_ success: Bool, _ message: String) throws {
            if !success { throw AppError(message) }
        }

        let mode = CommandLine.arguments[2]
        if mode == "--published" {
            let release = try await Releases.latest(.application)
            let expected = ProcessInfo.processInfo.environment["GITHUB_REF_NAME"] ?? ""
            if expected.hasPrefix("macos-v") {
                try expect(release.tag == expected, "The updater picked a different release")
            }
            let temporary = try Storage.temporaryDirectory()
            defer { Storage.remove(temporary) }
            let image = try await Releases.download(release, into: temporary)
            try await Releases.withImage(image, in: temporary) { mount in
                try await Releases.copyBundle(from: mount, to: temporary.appendingPathComponent("Update.app"),
                                              id: appID, tag: release.tag)
            }
            print("Updater selected and verified \(release.tag), its checksum, signature, version and architectures.")
            return
        }
        if mode != "--upstream" {
            let temporary = try Storage.temporaryDirectory()
            defer { Storage.remove(temporary) }
            let image = URL(fileURLWithPath: CommandLine.arguments[1])
            try await Releases.withImage(image, in: temporary) { mount in
                let app = temporary.appendingPathComponent("Verified.app")
                try await Releases.copyBundle(from: mount, to: app, id: appID)
                let controller = app.appendingPathComponent("Contents/MacOS/FlowsealControl")
                let helper = try Data(contentsOf: controller, options: .mappedIfSafe)
                try expect(Releases.isUniversalMachO(helper), "Universal system helper is present")
            }
            print("Verified the DMG, package signature, and both architectures in the app and helper.")
        }
        if mode == "--image" { return }

        try expect(Releases.isNewer("macos-v1.10.0", than: "macos-v1.2.0", for: .application),
                   "macOS version ordering")
        try expect((try? FlowsealPackage.members("zapret/bin/winws2.exe")) == nil, "Reject Windows archives")
        let fields = ["bin/utunws", "strategies.tsv", "ipset-none.txt", "ipset-any.txt"] +
            FlowsealPackage.lists.map { "default-lists/" + $0 }
        let listing = fields.map { "Renamed build/Other name.app/Contents/Resources/Payload/" + $0 }.joined(separator: "\n")
        let members = try FlowsealPackage.members(listing)
        try expect(members.count == fields.count, "Find the payload in a renamed app folder")
        try expect((try? FlowsealPackage.members(listing.replacingOccurrences(of: "Renamed build", with: ".."))) == nil,
                   "Reject traversal in a package member")
        let a = StrategyResult(id: "a", targets: [.init(target: "target 1", milliseconds: 220, status: "")])
        let b = StrategyResult(id: "b", targets: [.init(target: "target 1", milliseconds: 280, status: ""),
                                                .init(target: "target 2", milliseconds: 270, status: "")])
        let c = StrategyResult(id: "c", targets: [.init(target: "target 1", milliseconds: 140, status: ""),
                                                .init(target: "target 2", milliseconds: 130, status: "")])
        try expect(Engine.rank([a, b, c]).map(\.id) == ["c", "b", "a"], "Sort by reachability and latency")

        let manual = Strategy(id: "general-alt", title: "Alt")
        let leader = Strategy(id: "general", title: "General")
        var saved = Preferences()
        let legacy = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(saved))
        try expect(legacy.manualStrategyID == nil, "Load preferences from before manual choice")
        saved.manualStrategyID = manual.id
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(saved))
        try expect(Engine.manualChoice(restored.manualStrategyID, in: [leader, manual]) == manual &&
                   Engine.manualChoice(restored.manualStrategyID, in: [leader]) == nil,
                   "A saved row survives sorting and falls back when missing")
        try expect(!Engine.canSwitch(saved, manual: false, sinceSwitch: 650), "Autoconnect disabled")
        saved.connectAtLaunch = true
        try expect(Engine.canSwitch(saved, manual: false, sinceSwitch: 650) &&
                   !Engine.canSwitch(saved, manual: true, sinceSwitch: 650) &&
                   !Engine.canSwitch(saved, manual: false, sinceSwitch: 590), "Manual choice and cooldown")
        saved.recoverConnection = false
        try expect(!Engine.canSwitch(saved, manual: false, sinceSwitch: 650), "Recovery disabled")
        let ok = Engine.recoveryTargets.map { TargetResult(target: $0, milliseconds: 85, status: "HTTP 200") }
        let down = Engine.recoveryTargets.map { TargetResult(target: $0, milliseconds: nil, status: "Тайм-аут") }
        let dns = TargetResult(target: down[0].target, milliseconds: nil, status: "Ошибка DNS")
        let server = TargetResult(target: down[0].target, milliseconds: nil, status: "HTTP 503")
        let diagnostic = "BPF reinject: send failed\n"
        try expect(!FlowsealReply.repeatedDeliveryErrors(Data(diagnostic.utf8)) &&
                   FlowsealReply.repeatedDeliveryErrors(Data(String(repeating: diagnostic, count: 3).utf8)),
                   "Only repeated local delivery failures can trigger verification")
        try expect(Engine.discordUnavailable([down[0], down[1], ok[2]]) && !Engine.discordUnavailable(down) &&
                   !Engine.discordUnavailable([down[0], ok[1], ok[2]]) &&
                   !Engine.discordUnavailable([server, down[1], ok[2]]) &&
                   !Engine.discordUnavailable([dns, down[1], ok[2]]), "Ignore DNS, isolated and general outages")
        let reachable = StrategyResult(id: manual.id, targets: ok)
        try expect(Engine.standby([reachable], strategies: [leader, manual], active: leader) == manual &&
                   Engine.standby([reachable], strategies: [leader, manual], active: manual) == nil,
                   "Only known good, inactive strategies qualify as backups")
        print("Verified saved row selection, recovery controls, partial outages and cooldown.")

        let release = try await Releases.latest(.engine)
        try await Releases.installEngine(release)
        let profiles = try Product.engine.enginePackage.strategies()
        try expect(release.product.repository == "Flowseal/zapret-mac-discord-youtube"
            && Product.engine.installedTag == release.tag, "Install and record the official macOS package")
        print("Official Flowseal \(release.tag): validated \(profiles.count) utunws profiles.")
        let telegram = try await Releases.latest(.telegram)
        try await Releases.installTelegram(telegram)
        try expect(Product.telegram.installedTag == telegram.tag, "Install official universal Telegram bundle")
        print("Installed Flowseal TG WS Proxy \(telegram.tag).")
    }
}
