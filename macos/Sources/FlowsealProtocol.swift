import Darwin
import Foundation

struct FlowsealRequest: Codable {
    enum Action: String, Codable { case prepare, start, stop, status }
    let action: Action
    var tag: String? = nil
    var archive: Data? = nil
    var strategy: String? = nil
    var ipset: IPSetMode? = nil
    var exclusions: [String]? = nil
}

struct FlowsealReply: Codable {
    var running = false
    var error: String? = nil
    var deliveryTrouble = false

    static func repeatedDeliveryErrors(_ bytes: Data) -> Bool {
        String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline).lazy
            .filter { $0.contains("BPF reinject") || $0.contains("read utun:") }
            .prefix(3).count == 3
    }
}

// The authorization service gives both processes a private socket pair.
struct FlowsealChannel {
    static let maxFrame = 17 * 1024 * 1024
    let fd: Int32

    init(_ fd: Int32) {
        self.fd = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    func send<Value: Encodable>(_ value: Value) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Self.maxFrame else { throw AppError("Пакет Flowseal слишком большой.") }
        let length = UInt32(data.count).bigEndian
        try withUnsafeBytes(of: length) { try write($0) }
        try data.withUnsafeBytes { try write($0) }
    }

    func receive<Value: Decodable>(_ type: Value.Type, timeout: Int32 = -1) throws -> Value? {
        guard let header = try read(4, timeout: timeout) else { return nil }
        let size = header.reduce(0) { ($0 << 8) | Int($1) }
        guard size > 0, size <= Self.maxFrame, let data = try read(size, timeout: timeout) else {
            throw AppError("Повреждён ответ системного компонента Flowseal.")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func readable(timeout: Int32) throws -> Bool {
        while true {
            var socket = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&socket, 1, timeout)
            if result < 0 && errno == EINTR { continue }
            guard result >= 0 else { throw AppError("Канал системного компонента закрыт.") }
            return result > 0
        }
    }

    private func write(_ data: UnsafeRawBufferPointer) throws {
        guard let base = data.baseAddress else { return }
        var offset = 0
        while offset < data.count {
            let count = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw AppError("Системный компонент Flowseal завершился.") }
            offset += count
        }
    }

    private func read(_ size: Int, timeout: Int32) throws -> Data? {
        var data = Data(count: size)
        let received = try data.withUnsafeMutableBytes { bytes -> Bool in
            guard let base = bytes.baseAddress else { return false }
            var offset = 0
            while offset < size {
                guard try readable(timeout: timeout) else { throw AppError("Системный компонент Flowseal не ответил.") }
                let count = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        return received ? data : nil
    }
}
