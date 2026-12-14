import Darwin
import Foundation
import Security

actor FlowsealConnection {
    private var channel: FlowsealChannel?
    private var preparedTag: String?

    func activate(tag: String, strategy: Strategy, ipset: IPSetMode, exclusions: [String]) throws {
        if channel == nil {
            channel = try open()
        }
        if preparedTag != tag {
            let archive = try Data(contentsOf: Product.engine.engineArchive, options: .mappedIfSafe)
            try request(.init(action: .prepare, tag: tag, archive: archive))
            preparedTag = tag
        }
        let reply = try request(.init(action: .start, strategy: strategy.id, ipset: ipset, exclusions: exclusions))
        guard reply.running else { throw AppError("Движок Flowseal не запустился.") }
    }

    func running() throws -> Bool {
        guard channel != nil else { return false }
        return try request(.init(action: .status)).running
    }

    func stop() throws {
        if channel != nil { try request(.init(action: .stop)) }
    }

    func close() {
        if let channel { Darwin.close(channel.fd) }
        channel = nil
        preparedTag = nil
    }

    @discardableResult
    private func request(_ value: FlowsealRequest) throws -> FlowsealReply {
        guard let channel else { throw AppError("Системный компонент Flowseal не запущен.") }
        let reply: FlowsealReply
        do {
            try channel.send(value)
            guard let response = try channel.receive(FlowsealReply.self, timeout: 45_000) else {
                throw AppError("Системный компонент Flowseal завершился.")
            }
            reply = response
        } catch {
            close()
            throw error
        }
        if let error = reply.error { throw AppError(error) }
        return reply
    }

    private func open() throws -> FlowsealChannel {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/FlowsealControl")
        guard Storage.files.isExecutableFile(atPath: helper.path) else {
            throw AppError("Системный компонент Flowseal отсутствует в приложении.")
        }
        var authorization: AuthorizationRef?
        let status = kAuthorizationRightExecute.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { pointer in
                var rights = AuthorizationRights(count: 1, items: pointer)
                return AuthorizationCreate(&rights, nil, [.extendRights, .interactionAllowed], &authorization)
            }
        }
        guard status == errAuthorizationSuccess, let authorization else {
            throw AppError("Для запуска Flowseal нужно подтверждение администратора macOS.")
        }
        defer { AuthorizationFree(authorization, []) }

        let uid = String(getuid())
        var file: UnsafeMutablePointer<FILE>?
        let launched = helper.path.withCString { executable in
            guard let argument = strdup(uid) else { return errAuthorizationInternal }
            defer { free(argument) }
            let args: [UnsafeMutablePointer<CChar>?] = [argument, nil]
            // The C API imports argv's entries as non-optional, but requires a null terminator.
            return args.withUnsafeBufferPointer { buffer in
                buffer.baseAddress!.withMemoryRebound(to: UnsafeMutablePointer<CChar>.self, capacity: buffer.count) {
                    AuthorizationExecuteWithPrivileges(authorization, executable, [], $0, &file)
                }
            }
        }
        guard launched == errAuthorizationSuccess, let file else {
            throw AppError("macOS не запустила системный компонент Flowseal (код \(launched)).")
        }
        let descriptor = dup(fileno(file))
        fclose(file)
        guard descriptor >= 0 else { throw AppError("Не удалось открыть канал Flowseal.") }
        let channel = FlowsealChannel(descriptor)
        do {
            guard let ready = try channel.receive(FlowsealReply.self, timeout: 8_000) else {
                throw AppError("Системный компонент Flowseal не ответил.")
            }
            if let error = ready.error { throw AppError(error) }
            return channel
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }
}
