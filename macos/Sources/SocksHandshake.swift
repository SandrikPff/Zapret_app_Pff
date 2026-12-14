import Darwin
import Foundation
import Network

// Resolve domains outside tpws. Its macOS DNS worker can terminate on modern system resolvers.
enum SocksHandshake {
    private struct Destination {
        let version: UInt8
        let address: [UInt8]
        let port: [UInt8]
    }

    static func prepare(client: NWConnection, upstream: NWConnection) async throws {
        let header = try await receive(client, count: 2)
        let version = header[0]
        do {
            let destination: Destination
            switch version {
            case 5: destination = try await socks5(client, methodCount: Int(header[1]))
            case 4: destination = try await socks4(client, command: header[1])
            default: throw AppError("Неизвестный протокол SOCKS.")
            }
            try await send([5, 1, 0], to: upstream)
            let method = try await receive(upstream, count: 2)
            guard method == [5, 0] else { throw AppError("tpws отклонил приветствие SOCKS5.") }

            try await send([5, 1, 0] + destination.address + destination.port, to: upstream)
            let response = try await receive(upstream, count: 4)
            guard response[0] == 5 else { throw AppError("Некорректный ответ tpws.") }
            let bound = try await wireAddress(response[3], on: upstream)
            let port = try await receive(upstream, count: 2)
            guard response[1] == 0 else {
                try await reject(version, code: response[1], on: client)
                throw Rejected()
            }
            if destination.version == 5 {
                try await send(response + bound + port, to: client)
            } else {
                try await send([0, 90, 0, 0, 0, 0, 0, 0], to: client)
            }
        } catch is Rejected {
            throw AppError("tpws отклонил запрос SOCKS.")
        } catch {
            if version == 4 || version == 5 { try? await reject(version, code: 4, on: client) }
            throw error
        }
    }

    private struct Rejected: Error {}

    private static func socks5(_ client: NWConnection, methodCount: Int) async throws -> Destination {
        guard methodCount > 0 else { throw AppError("Клиент SOCKS5 не передал способ подключения.") }
        let methods = try await receive(client, count: methodCount)
        guard methods.contains(0) else {
            try? await send([5, 255], to: client)
            throw Rejected()
        }
        try await send([5, 0], to: client)
        let request = try await receive(client, count: 4)
        guard request[0] == 5, request[1] == 1, request[2] == 0 else {
            try? await reject(5, code: 7, on: client)
            throw Rejected()
        }
        let bytes = try await wireAddress(request[3], on: client)
        let port = try await receive(client, count: 2)
        if request[3] == 3 {
            let resolved = try await resolve(Array(bytes.dropFirst()))
            return Destination(version: 5, address: resolved, port: port)
        }
        return Destination(version: 5, address: [request[3]] + bytes, port: port)
    }

    private static func socks4(_ client: NWConnection, command: UInt8) async throws -> Destination {
        guard command == 1 else { throw AppError("Команда SOCKS4 недоступна.") }
        let fields = try await receive(client, count: 6)
        _ = try await terminatedField(on: client)
        let ip = Array(fields.suffix(4))
        let port = Array(fields.prefix(2))
        if ip.prefix(3) == [0, 0, 0] && ip[3] != 0 {
            let name = try await terminatedField(on: client)
            return Destination(version: 4, address: try await resolve(name), port: port)
        }
        return Destination(version: 4, address: [1] + ip, port: port)
    }

    private static func reject(_ version: UInt8, code: UInt8, on connection: NWConnection) async throws {
        if version == 5 {
            try await send([5, code, 0, 1, 0, 0, 0, 0, 0, 0], to: connection)
        } else {
            try await send([0, 91, 0, 0, 0, 0, 0, 0], to: connection)
        }
    }

    private static func terminatedField(on connection: NWConnection) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        for _ in 0..<256 {
            let byte = try await receive(connection, count: 1)[0]
            if byte == 0 { return bytes }
            bytes.append(byte)
        }
        throw AppError("Запрос SOCKS4 слишком длинный.")
    }

    private static func wireAddress(_ type: UInt8, on connection: NWConnection) async throws -> [UInt8] {
        switch type {
        case 1: return try await receive(connection, count: 4)
        case 4: return try await receive(connection, count: 16)
        case 3:
            let size = try await receive(connection, count: 1)[0]
            guard size > 0 else { throw AppError("В запросе SOCKS нет домена.") }
            return [size] + (try await receive(connection, count: Int(size)))
        default: throw AppError("Неизвестный тип адреса SOCKS.")
        }
    }

    private static func receive(_ connection: NWConnection, count: Int) async throws -> [UInt8] {
        try await Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == count { continuation.resume(returning: Array(data)) }
                else { continuation.resume(throwing: AppError("Соединение SOCKS закрыто.")) }
            }
        }
    }

    private static func send(_ bytes: [UInt8], to connection: NWConnection) async throws {
        try await Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func resolve(_ data: [UInt8]) async throws -> [UInt8] {
        guard let host = String(bytes: data, encoding: .utf8), !host.isEmpty,
              !host.utf8.contains(0) else { throw AppError("Некорректный домен SOCKS.") }
        return try await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            hints.ai_protocol = IPPROTO_TCP
            var head: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &head) == 0, let head else {
                throw AppError("DNS не вернул адрес.")
            }
            defer { freeaddrinfo(head) }
            var item: UnsafeMutablePointer<addrinfo>? = head
            while let current = item {
                if let address = current.pointee.ai_addr {
                    if current.pointee.ai_family == AF_INET {
                        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                        return [1] + withUnsafeBytes(of: ip) { Array($0) }
                    }
                    if current.pointee.ai_family == AF_INET6 {
                        let ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                        return [4] + withUnsafeBytes(of: ip) { Array($0) }
                    }
                }
                item = current.pointee.ai_next
            }
            throw AppError("DNS не вернул адрес.")
        }.value
    }
}
