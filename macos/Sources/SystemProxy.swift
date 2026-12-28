import Foundation
import Security
import SystemConfiguration

struct NetworkService: Identifiable {
    let id: String
    let name: String
}

struct SocksFields: Codable, Equatable {
    let enabled: Int?
    let host: String?
    let port: Int?

    static let enabledKey = kSCPropNetProxiesSOCKSEnable as String
    static let hostKey = kSCPropNetProxiesSOCKSProxy as String
    static let portKey = kSCPropNetProxiesSOCKSPort as String

    init(_ dictionary: [String: Any]) {
        enabled = dictionary[Self.enabledKey] as? Int
        host = dictionary[Self.hostKey] as? String
        port = dictionary[Self.portKey] as? Int
    }

    init(port: UInt16) {
        enabled = 1
        host = "127.0.0.1"
        self.port = Int(port)
    }

    func apply(to dictionary: inout [String: Any]) {
        dictionary[Self.enabledKey] = enabled
        dictionary[Self.hostKey] = host
        dictionary[Self.portKey] = port
    }
}

struct ProxySnapshot: Codable {
    let serviceID: String
    let original: SocksFields
    let managed: SocksFields
}

@MainActor
final class SystemProxy {
    private var authorization: AuthorizationRef?

    deinit {
        if let authorization { AuthorizationFree(authorization, []) }
    }

    static var primaryServiceID: String? {
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Global/" + family
            if let state = SCDynamicStoreCopyValue(nil, key as CFString) as? [String: Any],
               let id = state["PrimaryService"] as? String {
                return id
            }
        }
        return nil
    }

    // utunws binds to a physical interface and its router. Ignore virtual adapters and
    // IPv6 address churn when deciding whether that binding may have gone stale.
    static var ipv4Route: String? {
        guard let state = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let interface = state["PrimaryInterface"] as? String, !interface.hasPrefix("utun"),
              let gateway = state["Router"] as? String else { return nil }
        return interface + "/" + gateway
    }

    static func services() -> [NetworkService] {
        guard let preferences = SCPreferencesCreate(nil, appName as CFString, nil),
              let set = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] else { return [] }
        return services.filter { SCNetworkServiceGetEnabled($0) }.compactMap { service in
            guard let id = SCNetworkServiceGetServiceID(service) as String?,
                  let label = SCNetworkServiceGetName(service) as String? else { return nil }
            return NetworkService(id: id, name: label)
        }
    }

    func enable(on id: String, port: UInt16) throws {
        if Storage.files.fileExists(atPath: Storage.proxySnapshot.path) { try restore() }
        try modify(id: id) { configuration in
            let snapshot = ProxySnapshot(serviceID: id, original: SocksFields(configuration), managed: SocksFields(port: port))
            try Storage.write(snapshot, to: Storage.proxySnapshot)
            snapshot.managed.apply(to: &configuration)
            return true
        }
    }

    func restore() throws {
        guard Storage.files.fileExists(atPath: Storage.proxySnapshot.path) else { return }
        let snapshot = try Storage.read(ProxySnapshot.self, from: Storage.proxySnapshot)
        if let preferences = SCPreferencesCreate(nil, appName as CFString, nil) {
            guard SCNetworkServiceCopy(preferences, snapshot.serviceID as CFString) != nil else {
                try Storage.files.removeItem(at: Storage.proxySnapshot)
                return
            }
            if let configuration = Self.configuration(preferences, id: snapshot.serviceID),
               SocksFields(configuration) != snapshot.managed {
                try Storage.files.removeItem(at: Storage.proxySnapshot)
                return
            }
        }
        try modify(id: snapshot.serviceID) { configuration in
            guard SocksFields(configuration) == snapshot.managed else { return false }
            snapshot.original.apply(to: &configuration)
            return true
        }
        try Storage.files.removeItem(at: Storage.proxySnapshot)
    }

    private static func configuration(_ preferences: SCPreferences, id: String) -> [String: Any]? {
        guard let service = SCNetworkServiceCopy(preferences, id as CFString),
              let settings = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return nil }
        return SCNetworkProtocolGetConfiguration(settings) as? [String: Any] ?? [:]
    }

    private func modify(id: String, _ change: (inout [String: Any]) throws -> Bool) throws {
        if authorization == nil {
            let status = AuthorizationCreate(nil, nil, [.interactionAllowed, .extendRights], &authorization)
            guard status == errAuthorizationSuccess else { throw AppError("macOS не разрешила настроить SOCKS.") }
        }
        guard let authorization,
              let preferences = SCPreferencesCreateWithAuthorization(nil, appName as CFString, nil, authorization),
              SCPreferencesLock(preferences, false) else {
            throw AppError("macOS не дала доступ к сетевым настройкам.")
        }
        defer { SCPreferencesUnlock(preferences) }

        guard let service = SCNetworkServiceCopy(preferences, id as CFString),
              let settings = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
            throw AppError("Сетевой интерфейс с настройками SOCKS не найден.")
        }
        var configuration = SCNetworkProtocolGetConfiguration(settings) as? [String: Any] ?? [:]
        guard try change(&configuration) else { return }
        guard SCNetworkProtocolSetConfiguration(settings, configuration as CFDictionary),
              SCPreferencesCommitChanges(preferences),
              SCPreferencesApplyChanges(preferences) else {
            throw AppError("Не удалось применить настройки SOCKS. Код macOS \(SCError()).")
        }
    }
}
