import Darwin
import Foundation
import Network

@main
struct FlowsealControl {
    static func main() async {
        let channel = FlowsealChannel(STDIN_FILENO)
        do {
            guard geteuid() == 0, CommandLine.arguments.count == 2,
                  let uid = UInt32(CommandLine.arguments[1]), uid >= 501 else {
                throw AppError("Нужна авторизация администратора для входа в Flowseal.")
            }
            let controller = try FlowsealController(uid: uid)
            await controller.serve(channel)
        } catch {
            try? channel.send(FlowsealReply(error: error.localizedDescription))
        }
    }
}

private final class FlowsealController {
    private static let stateRoot = URL(fileURLWithPath: "/private/var/db/com.sandrikpff.zapret-flowseal", isDirectory: true)
    private static let anchor = "com.apple/zapret-app-pff"
    private static let pfctl = "/sbin/pfctl"
    private let uid: UInt32
    private let lock: Int32
    private let work: URL
    private let cache = stateRoot.appendingPathComponent("verified-archive.json")
    private let tokenFile = stateRoot.appendingPathComponent("pf-token")
    private var package: FlowsealPackage?
    private var engine: Process?
    private var engineLog: FileHandle?
    private var configDirectory: URL?
    private var token: UInt64?

    private struct VerifiedArchive: Codable {
        let tag: String
        let archive: Data
    }

    init(uid: UInt32) throws {
        self.uid = uid
        let path = Self.stateRoot.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw AppError("Не удалось создать системный каталог Flowseal.")
        }
        var directory = stat()
        guard lstat(path, &directory) == 0, directory.st_uid == 0,
              directory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              directory.st_mode & 0o077 == 0 else {
            throw AppError("Системный каталог Flowseal имеет неподходящие права.")
        }
        let fd = open(Self.stateRoot.appendingPathComponent("lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, mode_t(0o600))
        guard fd >= 0 else { throw AppError("Не удалось открыть блокировку Flowseal.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw AppError("Flowseal уже управляется другим экземпляром Zapret_app_Pff.")
        }
        work = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)
            .appendingPathComponent("zpff-" + UUID().uuidString, isDirectory: true)
        do {
            // utunws drops privileges after opening its tunnel, so its root-owned lists
            // must remain readable through the private, unlisted working directory.
            try Storage.files.createDirectory(at: work, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o711])
        } catch {
            close(fd)
            throw error
        }
        lock = fd
    }

    deinit {
        Storage.remove(work)
        close(lock)
    }

    func serve(_ channel: FlowsealChannel) async {
        if let old = try? String(contentsOf: tokenFile, encoding: .utf8), let previous = UInt64(old) {
            token = previous
            try? await stopEngine()
        }
        do {
            try channel.send(FlowsealReply())
            while true {
                if engine?.isRunning == false { try? await stopEngine() }
                if try !channel.readable(timeout: 1_000) { continue }
                guard let request = try channel.receive(FlowsealRequest.self, timeout: 15_000) else { break }
                let response: FlowsealReply
                do { response = try await handle(request) }
                catch { response = FlowsealReply(running: engine?.isRunning == true, error: error.localizedDescription) }
                try channel.send(response)
            }
        } catch {
            // The authorized app closed its side of the channel.
        }
        try? await stopEngine()
    }

    private func handle(_ request: FlowsealRequest) async throws -> FlowsealReply {
        switch request.action {
        case .prepare:
            guard let tag = request.tag, let data = request.archive,
                  data.count <= FlowsealPackage.maxArchiveSize else {
                throw AppError("Пакет Flowseal отсутствует или слишком большой.")
            }
            try await prepare(tag: tag, archive: data)
        case .start:
            guard let package, let id = request.strategy, let mode = request.ipset,
                  let strategy = try package.strategies().first(where: { $0.id == id }) else {
                throw AppError("Не найдена выбранная стратегия Flowseal.")
            }
            let domains = request.exclusions ?? []
            guard domains.count <= 256, domains.allSatisfy({ (try? checkedDomains($0)) == [$0] }) else {
                throw AppError("Некорректный список доменов-исключений.")
            }
            try await startEngine(package, strategy: strategy, ipset: mode, exclusions: domains)
        case .stop:
            try await stopEngine()
        case .status:
            if engine?.isRunning == false { try await stopEngine() }
            return FlowsealReply(running: engine?.isRunning == true, deliveryTrouble: deliveryTrouble())
        }
        return FlowsealReply(running: engine?.isRunning == true)
    }

    // Sample only new diagnostics from our own child. Do not send any log text to the UI.
    private func deliveryTrouble() -> Bool {
        guard let log = engineLog else { return false }
        do {
            let previous = try log.offset()
            let end = try log.seekToEnd()
            guard end > previous else { return false }
            let length = min(end - previous, 8192)
            try log.seek(toOffset: end - length)
            guard let data = try log.read(upToCount: Int(length)) else { return false }
            return FlowsealReply.repeatedDeliveryErrors(data)
        } catch { return false }
    }

    private func prepare(tag: String, archive: Data) async throws {
        let staged = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Storage.files.createDirectory(at: staged, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o711])
        let file = staged.appendingPathComponent("archive")
        try archive.write(to: file)
        let trusted = try? Storage.read(VerifiedArchive.self, from: cache)
        if trusted?.tag != tag || trusted?.archive != archive {
            let official = try await Releases.flowsealRelease(tag: tag)
            guard official.asset.size == archive.count,
                  "sha256:" + (try Releases.sha256(file)) == official.asset.digest?.lowercased() else {
                throw AppError("Архив не совпадает с опубликованным релизом Flowseal.")
            }
        }
        let extracted = try await FlowsealPackage.unpack(file, to: staged.appendingPathComponent("Payload"))
        if trusted?.tag != tag || trusted?.archive != archive {
            try JSONEncoder().encode(VerifiedArchive(tag: tag, archive: archive)).write(to: cache, options: .atomic)
        }
        package = extracted
    }

    private func startEngine(_ package: FlowsealPackage, strategy: Strategy, ipset: IPSetMode, exclusions: [String]) async throws {
        let gateway = try await defaultGateway()
        let mainRules = try await Command.run(Self.pfctl, ["-sr"])
        guard mainRules.status == 0, mainRules.output.contains("com.apple/*") else {
            throw AppError("В macOS отсутствует стандартный сетевой якорь PF.")
        }

        let configRoot = work.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Storage.files.createDirectory(at: configRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o711])
        let config = try package.configuration(for: strategy, mode: ipset, exclusions: exclusions, in: configRoot)
        do { try await stopEngine() }
        catch { Storage.remove(configRoot); throw error }
        configDirectory = configRoot

        do {
            let unit = try await availableTunnel()
            let device = "utun\(unit)"
            let child = Process()
            child.executableURL = package.executable
            child.arguments = ["@" + config.path]
            child.currentDirectoryURL = configRoot
            child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                 "ZAPRET_IFACE": gateway.interface,
                                 "ZAPRET_GATEWAY_MAC": gateway.mac,
                                 "ZAPRET_UTUN_UNIT": String(unit + 1)]
            child.standardInput = FileHandle.nullDevice
            let log = configRoot.appendingPathComponent("engine.log")
            Storage.files.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            engineLog = try? FileHandle(forReadingFrom: log)
            child.standardOutput = output
            child.standardError = output
            try child.run()
            engine = child

            var ready = false
            for _ in 0..<45 {
                if !child.isRunning { break }
                if try await Command.run("/sbin/ifconfig", [device]).status == 0 {
                    ready = true
                    break
                }
                try await Task.sleep(nanoseconds: 80_000_000)
            }
            guard ready, child.isRunning else {
                let details = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                throw AppError("Движок Flowseal не открыл туннель. " + details.suffix(600))
            }
            try await Command.checked("/sbin/ifconfig", [device, "10.77.0.1", "10.77.0.2",
                "netmask", "255.255.255.255", "up"], description: "Не удалось настроить туннель Flowseal")
            let enabled = try await Command.run(Self.pfctl, ["-E"])
            guard enabled.status == 0, let line = enabled.output.split(whereSeparator: \.isNewline).first(where: { $0.contains("Token") }),
                  let value = line.split(whereSeparator: \.isWhitespace).last.flatMap({ UInt64($0) }) else {
                throw AppError("macOS не выдала токен сетевого фильтра PF. " + enabled.output.prefix(240))
            }
            token = value
            try String(value).write(to: tokenFile, atomically: true, encoding: .utf8)
            let rules = """
                pass out quick route-to (\(device) 10.77.0.2) inet proto tcp from any to any port {80,443,2053,2083,2087,2096,8443} user \(uid) no state
                pass out quick route-to (\(device) 10.77.0.2) inet proto udp from any to any port {443,19294:19344,50000:50100} user \(uid) no state

                """
            let path = configRoot.appendingPathComponent("pf.conf")
            try rules.write(to: path, atomically: true, encoding: .utf8)
            try await Command.checked(Self.pfctl, ["-a", Self.anchor, "-f", path.path],
                description: "Не удалось подключить сетевой профиль Flowseal")
            guard child.isRunning else { throw AppError("Движок Flowseal завершился при включении.") }
        } catch {
            try? await stopEngine()
            throw error
        }
    }

    private func stopEngine() async throws {
        var error: Error?
        if let token {
            // Flush only this application's anchor and release only its PF reference.
            do {
                try await Command.checked(Self.pfctl, ["-a", Self.anchor, "-F", "rules"],
                    description: "Не удалось снять сетевой профиль Flowseal")
                _ = try? await Command.run(Self.pfctl, ["-X", String(token)])
                self.token = nil
                Storage.remove(tokenFile)
            } catch let failure {
                error = failure
            }
        }
        if let child = engine, child.isRunning {
            child.terminate()
            for _ in 0..<20 {
                if !child.isRunning { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
                child.waitUntilExit()
            }
        }
        engine = nil
        engineLog = nil
        if let configDirectory { Storage.remove(configDirectory) }
        configDirectory = nil
        if let error { throw error }
    }

    private func availableTunnel() async throws -> Int {
        for unit in 51...69 {
            if try await Command.run("/sbin/ifconfig", ["utun\(unit)"]).status != 0 { return unit }
        }
        throw AppError("Все локальные интерфейсы Flowseal заняты.")
    }

    private func defaultGateway() async throws -> (interface: String, mac: String) {
        let route = try await Command.run("/sbin/route", ["-n", "get", "default"])
        var fields: [String: String] = [:]
        for line in route.output.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.count >= 2 { fields[String(words[0])] = String(words[1]) }
        }
        guard route.status == 0, let interface = fields["interface:"], !interface.hasPrefix("utun"),
              let gateway = fields["gateway:"], IPv4Address(gateway) != nil else {
            throw AppError("Flowseal нужен активный IPv4-интерфейс с прямым шлюзом.")
        }
        _ = try? await Command.run("/sbin/ping", ["-n", "-c", "1", "-t", "1", gateway])
        let arp = try await Command.run("/usr/sbin/arp", ["-n", gateway])
        let words = arp.output.split(whereSeparator: \.isWhitespace)
        guard let at = words.firstIndex(of: "at"), words.indices.contains(at + 1) else {
            throw AppError("Не удалось определить MAC-адрес сетевого шлюза.")
        }
        let components = words[at + 1].split(separator: ":")
        guard components.count == 6, components.allSatisfy({ $0.count <= 2 && UInt8($0, radix: 16) != nil }) else {
            throw AppError("Сетевой шлюз ещё не ответил. Повторите подключение.")
        }
        let mac = components.map { String(format: "%02x", UInt8($0, radix: 16)!) }.joined(separator: ":")
        return (interface, mac)
    }
}
