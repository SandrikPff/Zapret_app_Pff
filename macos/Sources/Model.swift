import AppKit
import Combine
import Network
import ServiceManagement

struct UpdateNotice: Identifiable {
    let product: Product
    let title: String
    let detail: String
    var update: AvailableRelease? = nil

    var id: String { product.rawValue }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var preferences = Preferences() {
        didSet {
            do {
                try Storage.write(preferences, to: Storage.prefs)
                settingsError = nil
            } catch {
                settingsError = "Не удалось сохранить настройки. " + error.localizedDescription
            }
        }
    }
    @Published private(set) var settingsError: String?
    @Published var status = "Загрузка…"
    @Published var telegramStatus = "Готов к настройке"
    @Published private(set) var work: String?
    @Published private(set) var history: TestHistory?
    @Published private(set) var active: Strategy?
    @Published private var manualID: String?
    @Published private(set) var versions: [Product: String] = [:]
    @Published private(set) var updates: [Product: AvailableRelease] = [:]
    @Published private(set) var notices: [UpdateNotice] = []
    @Published private(set) var strategies: [Strategy] = []
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginPending = false
    @Published private(set) var telegramRunning = false
    @Published var telegramSettings = TelegramSettings()
    @Published var page: Page = .strategies

    enum Page: String, CaseIterable {
        case strategies = "Стратегии"
        case telegram = "TG WS Proxy"
        case settings = "Настройки"
    }

    private let legacyProxy = SystemProxy()
    private let flowseal = FlowsealConnection()
    private let telegram = TelegramProxy()
    private let login = SMAppService.loginItem(identifier: loginItemID)
    private var monitoring: Task<Void, Never>?
    private var started = false
    private let network = NWPathMonitor()
    private var networkCheck: Task<Void, Never>?
    private var connectedRoute: String?
    private var pathLost = false
    private var lastRestart = Date.distantPast
    private var lastNetworkCheck = Date.distantPast
    private var lastSwitch = Date.distantPast
    private var engineTag: String?
    private var telegramObserver: NSObjectProtocol?
    private let historyFile = Storage.directory.appendingPathComponent("test-history.json")

    private(set) var relaunching = false
    let trayLaunch = ProcessInfo.processInfo.arguments.contains("--tray")

    var ranked: [StrategyResult] {
        guard let history, history.tag == engineTag, history.ipset == ipsetMode,
              history.exclusions == (try? checkedDomains(preferences.excludedDomains)) else { return [] }
        return Engine.rank(history.results)
    }
    var best: Strategy? {
        guard let first = ranked.first(where: { $0.passed > 0 }) else { return nil }
        return strategies.first { $0.id == first.id }
    }

    var manual: Strategy? { Engine.manualChoice(manualID, in: strategies) }
    var selected: Strategy? { active ?? manual ?? best ?? defaultStrategy }

    var ipsetMode: IPSetMode { preferences.ipsetMode ?? .none }
    var defaultStrategy: Strategy? {
        strategies.first { $0.id == "general-simple-fake" } ?? strategies.first
    }
    var engineVersion: String { versions[.engine] ?? "—" }
    var telegramVersion: String { versions[.telegram] ?? "—" }
    var canAct: Bool { work == nil }

    private init() {
        if Storage.files.fileExists(atPath: Storage.prefs.path) {
            do {
                preferences = try Storage.read(Preferences.self, from: Storage.prefs)
            } catch {
                settingsError = "Не удалось прочитать сохранённые настройки. " + error.localizedDescription
            }
        }
        if !preferences.connectAtLaunch { manualID = preferences.manualStrategyID }
        history = try? Storage.read(TestHistory.self, from: historyFile)
        syncVersions()
        refreshLogin()
        telegramSettings = (try? TelegramProxy.settings()) ?? TelegramSettings()
        telegram.onOpenFailed = { [weak self] in self?.telegramStatus = "Не удалось открыть Telegram." }
        telegramObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncTelegram() }
        }
    }

    func refreshLogin() {
        loginPending = login.status == .requiresApproval
        loginEnabled = [.enabled, .requiresApproval].contains(login.status)
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled && !loginEnabled {
                try login.register()
            } else if !enabled && loginEnabled {
                try login.unregister()
                setAutoconnect(false)
                preferences.telegramAtLaunch = false
            }
        } catch {
            status = "Не удалось изменить запуск при входе. " + error.localizedDescription
        }
        refreshLogin()
    }

    func setAutoconnect(_ enabled: Bool) {
        if enabled && !loginEnabled { setLogin(true) }
        let next = enabled && loginEnabled
        if next != preferences.connectAtLaunch {
            if !next, let active { preferences.manualStrategyID = active.id }
            manualID = next ? nil : preferences.manualStrategyID
            preferences.connectAtLaunch = next
            networkCheck?.cancel()
        }
    }

    func setTelegramStartup(_ enabled: Bool) {
        if enabled && !loginEnabled { setLogin(true) }
        preferences.telegramAtLaunch = enabled && loginEnabled
    }

    func showLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private func syncVersions() {
        engineTag = Product.engine.installedTag
        versions = Dictionary(uniqueKeysWithValues: Product.allCases.compactMap { product in
            product.installedTag.map { (product, product.display($0)) }
        })
        strategies = versions[.engine] != nil ? (try? Product.engine.enginePackage.strategies()) ?? [] : []
    }

    private func syncTelegram() {
        if !telegram.running { telegram.clear() }
        telegramRunning = telegram.running
    }

    private func notice(_ value: UpdateNotice) {
        notices.removeAll { $0.product == value.product }
        notices.append(value)
    }

    func dismiss(_ notice: UpdateNotice) {
        notices.removeAll { $0.id == notice.id }
    }

    func bootstrap() async {
        guard !started else { return }
        started = true
        work = "Проверка обновлений"
        status = "Проверяем GitHub…"
        defer { work = nil }
        do {
            try Storage.prepare()
            try legacyProxy.restore()
        } catch {
            status = error.localizedDescription
        }

        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--updated"), args.indices.contains(index + 1) {
            notice(.init(product: .application, title: "\(appName) обновлён",
                         detail: "\(args[index + 1]) → \(appVersion)"))
            if loginEnabled {
                try? await login.unregister()
                try? login.register()
                refreshLogin()
            }
        }
        try? await checkUpdates(Product.allCases)
        if let update = updates[.application], preferences.autoUpdateApp {
            await install(update)
            if relaunching { return }
        }
        if let update = updates[.engine], preferences.autoUpdateEngine || versions[.engine] == nil {
            await install(update)
        }
        if let update = updates[.telegram],
           (versions[.telegram] != nil && preferences.autoUpdateTelegram) || preferences.telegramAtLaunch && versions[.telegram] == nil {
            await install(update)
        }

        if let defaultStrategy {
            status = "Готово к подключению. Подтвердите запуск Flowseal в macOS."
            if preferences.connectAtLaunch {
                if history?.network != SystemProxy.primaryServiceID { history = nil }
                if preferences.testAtLaunch && best == nil { await runTest(full: false) }
                await safeConnect(best ?? defaultStrategy)
            }
        } else {
            status = "Не удалось подготовить ZapretMac. Откройте настройки, чтобы повторить установку."
        }
        if preferences.telegramAtLaunch && Product.telegram.installedTag != nil { await startTelegram() }
        startMonitoring()
    }

    func check(_ product: Product) {
        perform("Проверка GitHub") {
            do {
                try await self.checkUpdates([product])
                if self.updates[product] == nil { self.status = "\(product.title) уже обновлён." }
            } catch {
                self.status = error.localizedDescription
            }
        }
    }

    private func checkUpdates(_ products: [Product]) async throws {
        struct Lookup {
            let product: Product
            let result: Result<AvailableRelease, Error>
        }
        var failed: Error?
        await withTaskGroup(of: Lookup.self) { group in
            for product in products {
                group.addTask {
                    do { return Lookup(product: product, result: .success(try await Releases.latest(product))) }
                    catch { return Lookup(product: product, result: .failure(error)) }
                }
            }
            for await lookup in group {
                switch lookup.result {
                case .success(let release):
                    guard Releases.isNewer(release.tag, than: release.product.installedTag, for: release.product) else {
                        updates[release.product] = nil
                        continue
                    }
                    updates[release.product] = release
                    if release.product != .telegram || versions[.telegram] != nil {
                        notice(.init(product: release.product, title: "Новый релиз \(release.product.title)",
                            detail: "Доступна версия \(release.product.display(release.tag)).",
                            update: release))
                    }
                case .failure(let error):
                    failed = error
                }
            }
        }
        if products.count == 1, let failed { throw failed }
    }

    func update(_ product: Product) {
        perform("Обновление \(product.title)") {
            do {
                if self.updates[product] == nil { try await self.checkUpdates([product]) }
                if let release = self.updates[product] {
                    await self.install(release)
                } else {
                    self.status = "\(product.title) уже обновлён."
                }
            } catch {
                self.status = error.localizedDescription
            }
        }
    }

    private func install(_ release: AvailableRelease) async {
        do {
            let product = release.product
            work = "Загрузка \(product.title)"
            if product == .application {
                guard active == nil, !telegram.running else {
                    throw AppError("Отключите Flowseal и TG WS Proxy перед перезапуском приложения.")
                }
                try await Releases.installApplication(release, inMenu: trayLaunch || NSApp.windows.allSatisfy { !$0.isVisible })
                relaunching = true
                NSApp.terminate(nil)
                return
            }
            if product == .engine {
                // A running session retains its loaded package until the next connect.
                try await Releases.installEngine(release)
            } else {
                let restart = telegram.running
                if restart { try await telegram.stop(); syncTelegram() }
                do {
                    try await Releases.installTelegram(release)
                } catch {
                    if restart { await startTelegram() }
                    throw error
                }
                if restart { await startTelegram() }
            }
            syncVersions()
            updates[product] = nil
            notice(.init(product: product, title: "\(product.title) обновлён",
                         detail: "Установлена версия \(product.display(release.tag))."))
            status = "Установлено обновление \(product.title)."
        } catch {
            status = error.localizedDescription
            notice(.init(product: release.product, title: "Обновление \(release.product.title) доступно",
                         detail: error.localizedDescription, update: release))
        }
    }

    private func perform(_ title: String, operation: @escaping @MainActor () async -> Void) {
        guard canAct else { return }
        networkCheck?.cancel()
        work = title
        Task {
            defer { work = nil }
            await operation()
        }
    }

    func test(full: Bool) {
        guard !(full && active != nil) else { return }
        perform(active != nil ? "Проверка связи" : full ? "Полный тест" : "Тест лучшего") { await self.runTest(full: full) }
    }

    private func runTest(full: Bool) async {
        guard let tag = Product.engine.installedTag, let defaultStrategy else {
            status = "Сначала установите ZapretMac."
            return
        }
        if let current = active {
            let result = StrategyResult(id: current.id, targets: await Engine.check(targets: Engine.targets))
            let latency = result.latency.map { " · \($0) мс" } ?? ""
            status = "\(current.title) · ответили \(result.passed) из \(Engine.targets.count)\(latency)."
            return
        }
        do {
            try legacyProxy.restore()
            let exclusions = try checkedDomains(preferences.excludedDomains)
            let mode = ipsetMode
            let network = SystemProxy.primaryServiceID ?? ""
            let cache = history.flatMap {
                $0.tag == tag && $0.network == network && $0.exclusions == exclusions && $0.ipset == mode ? $0 : nil
            }
            var results = cache?.results ?? []
            let leaders = Engine.rank(results).filter { $0.passed > 0 }
                .compactMap { result in strategies.first { $0.id == result.id } }
            var ordered: [Strategy] = []
            for item in leaders + [defaultStrategy] + strategies where !ordered.contains(item) {
                ordered.append(item)
            }
            let candidates = full ? strategies : Array(ordered.prefix(3))
            for strategy in candidates {
                try Task.checkCancellation()
                work = "Проверка «\(strategy.title)»"
                try await flowseal.activate(tag: tag, strategy: strategy, ipset: mode, exclusions: exclusions)
                let targets = await Engine.check(targets: Engine.targets)
                results.removeAll { $0.id == strategy.id }
                results.append(.init(id: strategy.id, targets: targets))
            }
            try await flowseal.stop()
            guard network == SystemProxy.primaryServiceID ?? "", exclusions == (try? checkedDomains(preferences.excludedDomains)),
                  mode == ipsetMode, tag == Product.engine.installedTag else {
                status = "Сеть или фильтры изменились во время теста. Запустите его ещё раз."
                return
            }
            let report = TestHistory(tag: tag, network: network, exclusions: exclusions, ipset: mode, date: Date(), results: results)
            try Storage.write(report, to: historyFile)
            history = report
            status = best == nil ? "Ни одна проверенная стратегия не получила ответ." : "Проверка завершена."
        } catch {
            try? await flowseal.stop()
            status = error.localizedDescription
        }
    }

    func toggleConnection() {
        if active != nil {
            perform("Отключение") {
                do { try await self.disconnect(); self.status = "Подключение выключено." }
                catch { self.status = error.localizedDescription }
            }
        } else if let selected {
            perform("Запуск Flowseal") { await self.safeConnect(selected) }
        } else {
            status = "Сначала установите ZapretMac в настройках."
        }
    }

    func choose(_ strategy: Strategy) {
        guard strategy.id != active?.id, strategies.contains(strategy) else { return }
        perform("Запуск Flowseal") {
            if await self.safeConnect(strategy) {
                self.manualID = strategy.id
                self.preferences.manualStrategyID = strategy.id
            }
        }
    }

    @discardableResult
    private func safeConnect(_ strategy: Strategy) async -> Bool {
        let previous = active
        do {
            try await connect(strategy)
            status = "Подключено · \(strategy.title)"
            return true
        } catch {
            if (try? await flowseal.status().running) != true {
                active = nil
                if let previous, previous.id != strategy.id {
                    try? await connect(previous)
                }
            }
            status = error.localizedDescription
            return false
        }
    }

    private func connect(_ strategy: Strategy) async throws {
        guard let tag = Product.engine.installedTag else { throw AppError("Сначала установите ZapretMac.") }
        try legacyProxy.restore()
        try await flowseal.activate(tag: tag, strategy: strategy, ipset: ipsetMode,
                                   exclusions: checkedDomains(preferences.excludedDomains))
        active = strategy
        connectedRoute = SystemProxy.ipv4Route
        pathLost = false
    }

    private func disconnect() async throws {
        try await flowseal.stop()
        active = nil
    }

    var hasLegacyProxy: Bool { Storage.files.fileExists(atPath: Storage.proxySnapshot.path) }

    func restoreProxy() {
        perform("Восстановление SOCKS") {
            do {
                try self.legacyProxy.restore()
                self.status = "Прежние настройки прокси восстановлены."
            } catch {
                self.status = error.localizedDescription
            }
        }
    }

    func verifyBrowser() {
        perform("Проверка Discord и YouTube") {
            let result = await Engine.check(targets: ["https://discord.com/", "https://www.youtube.com/"])
            self.status = result.map { row in
                let name = row.target.contains("discord") ? "Discord" : "YouTube"
                return name + " · " + row.status
            }.joined(separator: "   ")
        }
    }

    private func startMonitoring() {
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online: online) }
        }
        network.start(queue: DispatchQueue(label: "ZapretApp.network", qos: .utility))
        // Local IPC only. No curl, DNS, HTTP or strategy tests on this timer.
        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.checkLocalEngine()
            }
        }
    }

    private func checkLocalEngine() async {
        guard let active, canAct else { return }
        let reply = try? await flowseal.status()
        guard !Task.isCancelled, canAct, self.active == active else { return }
        if reply?.running == true {
            if reply?.deliveryTrouble == true, canSwitch, Date().timeIntervalSince(lastNetworkCheck) >= 120 {
                pathLost = true
                networkChanged(online: network.currentPath.status == .satisfied)
            }
            return
        }
        networkCheck?.cancel()
        self.active = nil
        guard preferences.recoverConnection, Date().timeIntervalSince(lastRestart) >= 120 else {
            status = "Движок Flowseal остановился. Стратегию можно запустить вручную."
            return
        }
        lastRestart = Date()
        work = "Перезапуск «\(active.title)»"
        defer { work = nil }
        await safeConnect(active)
    }

    private var canSwitch: Bool {
        Engine.canSwitch(preferences, manual: manual != nil, sinceSwitch: Date().timeIntervalSince(lastSwitch))
    }

    private func networkChanged(online: Bool) {
        guard let active, preferences.recoverConnection else { return }
        if !online {
            networkCheck?.cancel()
            pathLost = true
            return
        }
        guard canAct, pathLost || connectedRoute != SystemProxy.ipv4Route else { return }
        networkCheck?.cancel()
        networkCheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.checkRestoredNetwork(active)
        }
    }

    private func checkRestoredNetwork(_ current: Strategy) async {
        guard canAct, active == current, preferences.recoverConnection,
              let route = SystemProxy.ipv4Route else { return }
        let changed = connectedRoute != route
        guard changed || pathLost else { return }
        pathLost = false
        let standby = canSwitch ? Engine.standby(ranked, strategies: strategies, active: current) : nil
        guard changed || standby != nil, Date().timeIntervalSince(lastNetworkCheck) >= 120 else { return }
        lastNetworkCheck = Date()
        let first = await Engine.check(targets: Engine.recoveryTargets)
        guard !Task.isCancelled, first.prefix(2).allSatisfy({ $0.milliseconds == nil }) else {
            if !Task.isCancelled { connectedRoute = route }
            return
        }
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        guard !Task.isCancelled, SystemProxy.ipv4Route == route else { return }
        let second = await Engine.check(targets: Engine.recoveryTargets)
        guard !Task.isCancelled, canAct, active == current, preferences.recoverConnection,
              SystemProxy.ipv4Route == route else { return }
        if canSwitch, let standby, Engine.discordUnavailable(first), Engine.discordUnavailable(second) {
            lastSwitch = Date()
            work = "Восстановление связи"
            defer { work = nil }
            await safeConnect(standby)
        } else if changed && (first + second).allSatisfy(Engine.transportFailed) {
            // The old tunnel targets the previous router. Rebind the same profile, even if pinned.
            work = "Подключение к новой сети"
            defer { work = nil }
            await safeConnect(current)
        }
    }

    func telegramToggle() {
        perform(telegramRunning ? "Остановка TG WS Proxy" : "Запуск TG WS Proxy") {
            if self.telegram.running {
                do {
                    try await self.telegram.stop()
                    self.syncTelegram()
                    self.telegramStatus = "Прокси выключен."
                } catch {
                    self.telegramStatus = error.localizedDescription
                }
                return
            }
            do {
                if Product.telegram.installedTag == nil {
                    try await self.checkUpdates([.telegram])
                    if let update = self.updates[.telegram] { await self.install(update) }
                }
                try TelegramProxy.save(self.telegramSettings)
                await self.startTelegram()
            } catch {
                self.telegramStatus = error.localizedDescription
            }
        }
    }

    private func startTelegram() async {
        do {
            try await telegram.start()
            telegramSettings = try TelegramProxy.settings()
            telegramStatus = "Локальный прокси работает."
        } catch {
            telegramStatus = error.localizedDescription
        }
        syncTelegram()
    }

    func applyTelegramSettings() {
        perform("Настройки TG WS Proxy") {
            do {
                let restart = self.telegram.running
                let previous = try TelegramProxy.settings()
                try TelegramProxy.save(self.telegramSettings)
                let changed = try TelegramProxy.settings()
                if restart {
                    do { try await self.telegram.stop() }
                    catch { try? TelegramProxy.save(previous); throw error }
                }
                self.telegramSettings = changed
                if restart { await self.startTelegram() }
                else { self.telegramStatus = "Настройки сохранены." }
            } catch {
                self.telegramStatus = error.localizedDescription
            }
        }
    }

    func openTelegram() { telegram.openLink() }

    func quit() async throws {
        guard !relaunching else { return }
        guard work == nil else { throw AppError("Дождитесь завершения операции перед выходом.") }
        networkCheck?.cancel()
        work = "Отключение"
        defer { work = nil }
        try await disconnect()
        await flowseal.close()
        try await telegram.stop()
        monitoring?.cancel()
        network.cancel()
    }
}
