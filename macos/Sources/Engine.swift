import Darwin
import Foundation
import Network

struct Strategy: Identifiable, Equatable {
    let id: String
    let title: String
    let tls: [String]
    var http: [String] = ["--methodeol"]

    static let all: [Strategy] = [
        .init(id: "general", title: "General", tls: ["--split-pos=1,midsld"]),
        .init(id: "disorder", title: "TLS DISORDER", tls: ["--split-pos=1,midsld", "--disorder"]),
        .init(id: "sni", title: "TLS SNI SPLIT", tls: ["--split-pos=sniext+1"]),
        .init(id: "record", title: "TLS RECORD", tls: ["--tlsrec=midsld"]),
        .init(id: "split2", title: "TLS SPLIT2", tls: ["--split-pos=2", "--disorder"]),
        .init(id: "http", title: "HTTP ONLY", tls: [], http: ["--hostcase", "--hostspell=hoSt", "--methodspace"])
    ]

    func arguments(port: UInt16, exclusions: [String]) -> [String] {
        let filter = exclusions.isEmpty ? [] : ["--hostlist-exclude-domains=" + exclusions.joined(separator: ",")]
        var args = ["--socks", "--bind-addr=127.0.0.1", "--port=\(port)", "--no-resolve", "--filter-tcp=80"] + filter + http
        if !tls.isEmpty { args += ["--new", "--filter-tcp=443"] + filter + tls }
        return args
    }
}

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

    static func check(port: UInt16, targets: [String]) async -> [TargetResult] {
        await withTaskGroup(of: (Int, TargetResult).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask { (index, await check(port: port, target: target)) }
            }
            var completed: [(Int, TargetResult)] = []
            for await result in group { completed.append(result) }
            return completed.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
    }

    private static func check(port: UInt16, target: String) async -> TargetResult {
        let args = ["-q", "--noproxy", "", "--socks5", "127.0.0.1:\(port)",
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
        case 7, 97: error = "Нет соединения через SOCKS"
        case 28: error = "Тайм-аут"
        case 35, 60: error = "Ошибка TLS"
        default: error = "Нет ответа"
        }
        return .init(target: target, milliseconds: nil, status: error)
    }
}

@MainActor
final class RunningEngine {
    let process = Process()
    let port: UInt16

    init(executable: URL, strategy: Strategy, exclusions: [String]) throws {
        port = try unusedPort()
        process.executableURL = executable
        process.currentDirectoryURL = executable.deletingLastPathComponent()
        var arguments = strategy.arguments(port: port, exclusions: exclusions)
        #if ZAPRET_TEST
        arguments.insert("--debug=@\(Storage.log.path)", at: 0)
        arguments.insert("--debug-level=2", at: 1)
        #endif
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        // Route only startup errors to the log. No requests or payloads are logged.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if (try? Storage.prepare()) != nil {
            let log = open(Storage.log.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, mode_t(0o600))
            if log >= 0 { process.standardError = FileHandle(fileDescriptor: log, closeOnDealloc: true) }
        }
        try process.run()
    }

    var isRunning: Bool { process.isRunning }

    func ready() async throws {
        for _ in 0..<24 {
            try Task.checkCancellation()
            guard process.isRunning else {
                throw AppError("tpws завершился с кодом \(process.terminationStatus).")
            }
            if isListening(port) { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw AppError("tpws не открыл локальный SOCKS-порт.")
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}

// All relay state and connection callbacks stay on queue, including each session's state.
final class SocksRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: appID + ".socks")
    private let listener: NWListener
    private var backendPort: UInt16
    private var sessions: [UUID: Session] = [:]
    private var retired: [UInt16: @Sendable () -> Void] = [:]
    private var starting: CheckedContinuation<Void, Error>?

    init(backendPort: UInt16, port: UInt16 = 9880) throws {
        self.backendPort = backendPort
        guard let localPort = NWEndpoint.Port(rawValue: port) else {
            throw AppError("Некорректный локальный порт SOCKS.")
        }
        let config = NWParameters.tcp
        config.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: localPort)
        listener = try NWListener(using: config, on: localPort)
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.starting = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self, let starting = self.starting else { return }
                    switch state {
                    case .ready:
                        self.starting = nil
                        starting.resume()
                    case .failed(let error), .waiting(let error):
                        self.starting = nil
                        starting.resume(throwing: error)
                    case .cancelled:
                        self.starting = nil
                        starting.resume(throwing: CancellationError())
                    default: break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                self.listener.start(queue: self.queue)
            }
        }
    }

    private func accept(_ client: NWConnection) {
        guard case .hostPort(let peer, _) = client.endpoint,
              peer == .ipv4(IPv4Address("127.0.0.1")!) || peer == .ipv6(IPv6Address("::ffff:127.0.0.1")!),
              sessions.count < 256, let port = NWEndpoint.Port(rawValue: backendPort) else {
            client.cancel()
            return
        }
        let upstream = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let session = Session(client: client, upstream: upstream, backendPort: backendPort)
        sessions[session.id] = session
        session.finished = { [weak self] in
            self?.sessions.removeValue(forKey: session.id)
            self?.retireIfIdle(session.backendPort)
        }
        session.start(on: queue)
    }

    func switchBackend(to port: UInt16, whenDrained finished: @escaping @Sendable () -> Void) {
        queue.async {
            let old = self.backendPort
            self.backendPort = port
            self.retired[old] = finished
            self.retireIfIdle(old)
        }
    }

    private func retireIfIdle(_ port: UInt16) {
        guard !sessions.values.contains(where: { $0.backendPort == port }) else { return }
        retired.removeValue(forKey: port)?()
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for session in Array(self.sessions.values) { session.close() }
            for finish in self.retired.values { finish() }
            self.retired.removeAll()
        }
    }

    private final class Session: @unchecked Sendable {
        let id = UUID()
        let client: NWConnection
        let upstream: NWConnection
        let backendPort: UInt16
        var finished: (() -> Void)?
        private var sidesFinished = 0
        private var handshake: Task<Void, Never>?

        init(client: NWConnection, upstream: NWConnection, backendPort: UInt16) {
            self.client = client
            self.upstream = upstream
            self.backendPort = backendPort
        }

        func start(on queue: DispatchQueue) {
            for connection in [client, upstream] {
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .failed, .waiting: self?.close()
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
            handshake = Task { [weak self] in
                guard let self else { return }
                do {
                    try await SocksHandshake.prepare(client: self.client, upstream: self.upstream)
                    queue.async {
                        guard self.finished != nil else { return }
                        self.handshake = nil
                        self.forward(self.client, to: self.upstream)
                        self.forward(self.upstream, to: self.client)
                    }
                } catch {
                    queue.async { self.close() }
                }
            }
            queue.asyncAfter(deadline: .now() + 16) { [weak self] in
                if let self, self.handshake != nil { self.close() }
            }
        }

        private func forward(_ source: NWConnection, to destination: NWConnection) {
            source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, end, error in
                guard let self, self.finished != nil else { return }
                if error != nil { self.close(); return }
                destination.send(content: data, contentContext: end ? .finalMessage : .defaultMessage, isComplete: true,
                                 completion: .contentProcessed { [weak self] error in
                    guard let self, self.finished != nil else { return }
                    if error != nil { self.close(); return }
                    if end {
                        self.sidesFinished += 1
                        if self.sidesFinished == 2 { self.close() }
                    } else {
                        self.forward(source, to: destination)
                    }
                })
            }
        }

        func close() {
            let completion = finished
            finished = nil
            handshake?.cancel()
            handshake = nil
            client.cancel()
            upstream.cancel()
            completion?()
        }
    }
}
