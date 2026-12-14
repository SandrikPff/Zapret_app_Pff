import AppKit
import CryptoKit
import Foundation

enum Product: String, CaseIterable, Identifiable {
    case engine, application, telegram

    var id: String { rawValue }

    var title: String {
        switch self {
        case .engine: return "ZapretMac · Flowseal"
        case .application: return appName
        case .telegram: return "TG WS Proxy"
        }
    }

    var repository: String {
        switch self {
        case .engine: return "Flowseal/zapret-mac-discord-youtube"
        case .application: return "SandrikPff/Zapret_app_Pff"
        case .telegram: return "Flowseal/tg-ws-proxy"
        }
    }

    var directory: URL { Storage.directory.appendingPathComponent(self == .engine ? "flowseal" : rawValue, isDirectory: true) }
    var record: URL { directory.appendingPathComponent("release.json") }

    var installedTag: String? {
        if self == .application { return "macos-v" + appVersion }
        if self == .engine, !Storage.files.isReadableFile(atPath: engineArchive.path) { return nil }
        guard Storage.files.isExecutableFile(atPath: executable.path) else { return nil }
        return (try? Storage.read(InstalledRelease.self, from: record))?.tag
    }

    var bundle: URL {
        directory.appendingPathComponent("TG WS Proxy.app", isDirectory: true)
    }

    var executable: URL {
        if self == .engine { return enginePackage.executable }
        return Bundle(url: bundle)?.executableURL ?? bundle.appendingPathComponent("Contents/MacOS/TgWsProxy")
    }

    var enginePackage: FlowsealPackage { FlowsealPackage(root: directory.appendingPathComponent("Payload")) }
    var engineArchive: URL { directory.appendingPathComponent("flowseal-archive") }

    func display(_ tag: String) -> String {
        tag.replacingOccurrences(of: "macos-", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    func releaseURL(_ tag: String) -> URL {
        URL(string: "https://github.com/" + repository)!.appendingPathComponent("releases/tag/" + tag)
    }
}

struct InstalledRelease: Codable {
    let tag: String
}

struct ReleaseAsset: Decodable {
    let name: String
    let size: Int
    let digest: String?
    let browser_download_url: URL
}

struct GitHubRelease: Decodable {
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [ReleaseAsset]
}

struct AvailableRelease: Identifiable {
    let product: Product
    let tag: String
    let asset: ReleaseAsset

    var id: String { product.rawValue + ":" + tag }
}

enum Releases {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 300
        config.httpAdditionalHeaders = ["User-Agent": appName + "/" + appVersion]
        return URLSession(configuration: config)
    }()

    static func isNewer(_ candidate: String, than local: String?, for product: Product) -> Bool {
        guard versionComponents(product.display(candidate)) != nil else { return false }
        guard let local else { return true }
        return compare(product.display(candidate), product.display(local)) == .orderedDescending
    }

    static func versionComponents(_ value: String) -> [Int]? {
        let chunks = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !chunks.isEmpty, chunks.count <= 4 else { return nil }
        let numbers = chunks.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        return numbers.count == chunks.count ? numbers : nil
    }

    static func compare(_ left: String, _ right: String) -> ComparisonResult {
        guard let l = versionComponents(left), let r = versionComponents(right) else { return .orderedSame }
        for index in 0..<max(l.count, r.count) {
            let a = index < l.count ? l[index] : 0
            let b = index < r.count ? r[index] : 0
            if a != b { return a > b ? .orderedDescending : .orderedAscending }
        }
        return .orderedSame
    }

    static func latest(_ product: Product) async throws -> AvailableRelease {
        let suffix = product == .application ? "releases?per_page=50" : "releases/latest"
        let url = URL(string: "https://api.github.com/repos/\(product.repository)/\(suffix)")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host == "api.github.com", http.statusCode == 200 else {
            throw AppError("GitHub не вернул сведения о релизе \(product.title).")
        }
        let decoder = JSONDecoder()
        let candidates = product == .application
            ? try decoder.decode([GitHubRelease].self, from: data)
            : [try decoder.decode(GitHubRelease.self, from: data)]
        let matching = candidates.filter { release in
            !release.draft
            && (product == .application ? release.tag_name.hasPrefix("macos-v") : !release.prerelease)
            && versionComponents(product.display(release.tag_name)) != nil
        }.sorted { compare(product.display($0.tag_name), product.display($1.tag_name)) == .orderedDescending }

        for release in matching {
            if let asset = chooseAsset(release.assets, product: product, tag: release.tag_name) {
                try validate(asset, product: product, tag: release.tag_name)
                return AvailableRelease(product: product, tag: release.tag_name, asset: asset)
            }
        }
        throw AppError("В GitHub не найден подходящий релиз \(product.title) для macOS.")
    }

    static func chooseAsset(_ assets: [ReleaseAsset], product: Product, tag: String) -> ReleaseAsset? {
        switch product {
        case .engine:
            let archives = assets.filter {
                let name = $0.name.lowercased()
                return [".tar.gz", ".tar.xz", ".zip"].contains(where: name.hasSuffix)
                    && !["openwrt", "linux", "windows", "android", "freebsd"].contains(where: name.contains)
            }
            return archives.first(where: { $0.name == "ZapretMac-macOS-universal.zip" })
                ?? archives.first(where: { $0.name.lowercased().contains("mac") || $0.name.lowercased().contains("darwin") })
                ?? (archives.count == 1 ? archives.first : nil)
        case .telegram:
            let images = assets.filter {
                let name = $0.name.lowercased()
                return name.hasSuffix(".dmg") && (name.contains("mac") || name.contains("darwin"))
            }
            return images.first(where: { $0.name.lowercased().contains("universal") })
                ?? (images.count == 1 ? images.first : nil)
        case .application:
            return assets.first { $0.name == "Zapret_app_Pff-macOS.dmg" }
        }
    }

    static func validate(_ asset: ReleaseAsset, product: Product, tag: String) throws {
        let path = "/\(product.repository)/releases/download/\(tag)/\(asset.name)"
        guard asset.browser_download_url.scheme == "https",
              asset.browser_download_url.host == "github.com",
              asset.browser_download_url.path == path,
              asset.size > 0, asset.size <= (product == .engine ? FlowsealPackage.maxArchiveSize : 200_000_000),
              let digest = asset.digest, digest.hasPrefix("sha256:"),
              digest.count == 71,
              digest.dropFirst(7).utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
              }) else {
            throw AppError("У файла \(product.title) нет подходящего адреса, размера или SHA-256.")
        }
    }

    static func download(_ release: AvailableRelease, into directory: URL) async throws -> URL {
        try validate(release.asset, product: release.product, tag: release.tag)
        let (temporary, response) = try await session.download(from: release.asset.browser_download_url)
        defer { Storage.remove(temporary) }
        let allowedHosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url, url.scheme == "https", let host = url.host, allowedHosts.contains(host),
              try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == release.asset.size else {
            throw AppError("Размер или адрес полученного файла отличается от релиза GitHub.")
        }
        let path = directory.appendingPathComponent(release.product == .engine ? "zapret-archive" : "app.dmg")
        // Move before leaving URLSession's temporary download scope.
        try Storage.files.moveItem(at: temporary, to: path)
        let expected = release.asset.digest?.lowercased()
        let matches = try await Task.detached(priority: .utility) {
            "sha256:" + (try sha256(path)) == expected
        }.value
        guard matches else { throw AppError("Контрольная сумма файла не совпала с GitHub.") }
        return path
    }

    static func sha256(_ path: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: path)
        defer { try? file.close() }
        var hash = SHA256()
        while let block = try file.read(upToCount: 1 << 20), !block.isEmpty {
            hash.update(data: block)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func flowsealRelease(tag: String) async throws -> AvailableRelease {
        let product = Product.engine
        guard versionComponents(product.display(tag)) != nil, tag.utf8.count <= 32 else {
            throw AppError("Недопустимый номер релиза Flowseal.")
        }
        let url = URL(string: "https://api.github.com/repos/\(product.repository)/releases/tags/\(tag)")!
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url?.host == "api.github.com", http.statusCode == 200 else {
            throw AppError("GitHub не подтвердил релиз Flowseal \(tag).")
        }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard !release.draft, !release.prerelease, release.tag_name == tag,
              let asset = chooseAsset(release.assets, product: product, tag: tag) else {
            throw AppError("В релизе Flowseal отсутствует стабильный пакет macOS.")
        }
        try validate(asset, product: product, tag: tag)
        return AvailableRelease(product: product, tag: tag, asset: asset)
    }

    static func isUniversalMachO(_ data: Data) -> Bool {
        let headerSize = 8
        func bigEndian(at index: Int) -> UInt32 {
            data[index..<index + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        guard data.count >= headerSize else { return false }
        let magic = bigEndian(at: 0)
        guard magic == 0xcafebabe || magic == 0xcafebabf else { return false }
        let count = Int(bigEndian(at: 4))
        let entrySize = magic == 0xcafebabe ? 20 : 32
        guard (2...16).contains(count), data.count >= headerSize + count * entrySize else { return false }
        let cpus = Set((0..<count).map { bigEndian(at: headerSize + $0 * entrySize) })
        return cpus.contains(0x01000007) && cpus.contains(0x0100000c)
    }

    static func installEngine(_ release: AvailableRelease) async throws {
        let temporary = try Storage.temporaryDirectory()
        defer { Storage.remove(temporary) }
        let archive = try await download(release, into: temporary)
        try Storage.prepare()
        let staging = Storage.directory.appendingPathComponent(".flowseal-" + UUID().uuidString)
        defer { Storage.remove(staging) }
        try Storage.files.createDirectory(at: staging, withIntermediateDirectories: false)
        let package = try await FlowsealPackage.unpack(archive, to: staging.appendingPathComponent("Payload"))
        for strategy in try package.strategies() {
            let test = try Storage.temporaryDirectory()
            defer { Storage.remove(test) }
            let profile = try package.configuration(for: strategy, mode: .none, exclusions: [], in: test)
            let content = try String(contentsOf: profile, encoding: .utf8)
            try ("--dry-run\n" + content).write(to: profile, atomically: true, encoding: .utf8)
            try await Command.checked(package.executable.path, ["@" + profile.path],
                description: "Движок Flowseal не принимает стратегию \(strategy.title)")
        }
        try Storage.files.moveItem(at: archive, to: staging.appendingPathComponent("flowseal-archive"))
        try Storage.write(InstalledRelease(tag: release.tag), to: staging.appendingPathComponent("release.json"))
        if let backup = try Storage.replace(Product.engine.directory, with: staging) {
            Storage.remove(backup)
        }
    }

    static func withImage<Result>(
        _ image: URL,
        in temporary: URL,
        _ work: (URL) async throws -> Result
    ) async throws -> Result {
        let mount = temporary.appendingPathComponent("mount", isDirectory: true)
        try Storage.files.createDirectory(at: mount, withIntermediateDirectories: false)
        try await Command.checked("/usr/bin/hdiutil",
            ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path],
            description: "Не удалось открыть образ")
        do {
            let result = try await work(mount)
            try await detach(mount)
            return result
        } catch {
            try? await detach(mount)
            throw error
        }
    }

    private static func detach(_ mount: URL) async throws {
        try await Command.checked("/usr/bin/hdiutil", ["detach", mount.path], description: "Не удалось извлечь образ")
    }

    static func copyBundle(from mount: URL, to destination: URL, id: String, tag: String? = nil) async throws {
        let entries = try Storage.files.contentsOfDirectory(at: mount, includingPropertiesForKeys: [.isSymbolicLinkKey])
        let candidates = entries.filter {
            $0.pathExtension == "app" && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                && Bundle(url: $0)?.bundleIdentifier == id
        }
        guard candidates.count == 1, let bundle = Bundle(url: candidates[0]), let exe = bundle.executableURL,
              Storage.files.isExecutableFile(atPath: exe.path),
              isUniversalMachO(try Data(contentsOf: exe, options: .mappedIfSafe)) else {
            throw AppError("В образе не найдено ожидаемое приложение для Apple Silicon и Intel.")
        }
        if let tag {
            if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
               let numbers = versionComponents(minimum) {
                guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(
                    majorVersion: numbers[0], minorVersion: numbers.count > 1 ? numbers[1] : 0,
                    patchVersion: numbers.count > 2 ? numbers[2] : 0)) else {
                    throw AppError("Для новой версии приложения нужна macOS \(minimum) или новее.")
                }
            }
            let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            guard let version, versionComponents(version) != nil,
                  compare(version, Product.application.display(tag)) == .orderedSame else {
                throw AppError("Версия приложения в образе отличается от релиза GitHub.")
            }
        }
        try await Command.checked("/usr/bin/codesign",
            ["--verify", "--deep", "--strict", candidates[0].path], description: "Ошибка проверки пакета приложения")
        try await Command.checked("/usr/bin/ditto", [candidates[0].path, destination.path],
            description: "Не удалось скопировать приложение")
    }

    static func installTelegram(_ release: AvailableRelease) async throws {
        let temporary = try Storage.temporaryDirectory()
        defer { Storage.remove(temporary) }
        let image = try await download(release, into: temporary)
        try Storage.prepare()
        let staging = Storage.directory.appendingPathComponent(".telegram-" + UUID().uuidString)
        defer { Storage.remove(staging) }
        try Storage.files.createDirectory(at: staging, withIntermediateDirectories: false)
        try await withImage(image, in: temporary) { mount in
            try await copyBundle(from: mount, to: staging.appendingPathComponent("TG WS Proxy.app"),
                id: "com.tgwsproxy.app")
        }
        try Storage.write(InstalledRelease(tag: release.tag), to: staging.appendingPathComponent("release.json"))
        if let backup = try Storage.replace(Product.telegram.directory, with: staging) {
            Storage.remove(backup)
        }
    }

    @MainActor
    static func installApplication(_ release: AvailableRelease, inMenu: Bool) async throws {
        let target = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let parent = target.deletingLastPathComponent()
        let userApps = Storage.files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        guard ["/Applications", userApps.path].contains(parent.path),
              Storage.files.isWritableFile(atPath: parent.path) else {
            throw AppError("Для автоматической установки нужен доступ на запись в папку «Программы».")
        }

        let temporary = try Storage.temporaryDirectory()
        defer { Storage.remove(temporary) }
        let staging = parent.appendingPathComponent(".zapret-update-\(UUID().uuidString).app")
        defer { Storage.remove(staging) }
        let image = try await download(release, into: temporary)
        try await withImage(image, in: temporary) { mount in
            try await copyBundle(from: mount, to: staging, id: appID, tag: release.tag)
        }

        let backup = try Storage.replace(target, with: staging)
        do {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = !inMenu
            config.createsNewApplicationInstance = true
            config.arguments = ["--updated", appVersion] + (inMenu ? ["--tray"] : [])
            _ = try await NSWorkspace.shared.openApplication(at: target, configuration: config)
        } catch {
            Storage.remove(target)
            if let backup { try Storage.files.moveItem(at: backup, to: target) }
            throw error
        }
        if let backup { Storage.remove(backup) }
    }
}
