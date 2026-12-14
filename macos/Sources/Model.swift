import AppKit
import Combine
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
    private var failures = 0
    private var lastRecovery = Date.distantPast
    private var telegramObserver: NSObjectProtocol?
    private let historyFile = Storage.directory.appendingPathComponent("test-history.json")

    private(set) var relaunching = false
    let trayLaunch = ProcessInfo.processInfo.arguments.contains("--tray")

    var ranked: [StrategyResult] {
        guard let history, history.tag == Product.engine.installedTag, history.ipset == ipsetMode else { return [] }
        return Engine.rank(history.results)
    }
    var best: Strategy? {
        guard let first = ranked.first(where: { $0.passed > 0 }) else { return nil }
        return strategies.first { $0.id == first.id }
    }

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
                preferences.connectAtLaunch = false
                preferences.telegramAtLaunch = false
            }
        } catch {
            status = "Не удалось изменить запуск при входе. " + error.localizedDescription
        }
        refreshLogin()
    }

    func setAutoconnect(_ enabled: Bool) {
        if enabled && !loginEnabled { setLogin(true) }
        preferences.connectAtLaunch = enabled && loginEnabled
    }

    func setTelegramStartup(_ enabled: Bool) {
        if enabled && !loginEnabled { setLogin(true) }
        preferences.telegramAtLaunch = enabled && loginEnabled
    }

    func showLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    private func syncVersions() {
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
                if preferences.testAtLaunch || best == nil { await runTest(full: false) }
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
        work = title
        Task {
            defer { work = nil }
            await operation()
        }
    }

    func test(full: Bool) {
        perform(full ? "Полный тест" : "Тест лучшего") { await self.runTest(full: full) }
    }

    private func runTest(full: Bool) async {
        guard let tag = Product.engine.installedTag, let defaultStrategy else {
            status = "Сначала установите ZapretMac."
            return
        }
        let current = active
        do {
            try legacyProxy.restore()
            let exclusions = try checkedDomains(preferences.excludedDomains)
            let mode = ipsetMode
            let network = SystemProxy.primaryServiceID ?? ""
            let cache = history.flatMap {
                $0.tag == tag && $0.network == network && $0.exclusions == exclusions && $0.ipset == mode ? $0 : nil
            }
            var results = cache?.results ?? []
            if let current {
                let targets = await Engine.check(targets: Engine.targets)
                results.removeAll { $0.id == current.id }
                results.append(.init(id: current.id, targets: targets))
            } else {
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
            }
            guard network == SystemProxy.primaryServiceID ?? "", exclusions == (try? checkedDomains(preferences.excludedDomains)),
                  mode == ipsetMode, tag == Product.engine.installedTag else {
                status = "Сеть или фильтры изменились во время теста. Запустите его ещё раз."
                return
            }
            let report = TestHistory(tag: tag, network: network, exclusions: exclusions, ipset: mode, date: Date(), results: results)
            try Storage.write(report, to: historyFile)
            history = report
            if let current {
                let reached = results.first { $0.id == current.id }?.passed ?? 0
                status = "Проверка текущей стратегии · \(reached) из \(Engine.targets.count) целей"
            } else {
                status = best == nil ? "Ни одна проверенная стратегия не получила ответ." : "Проверка завершена."
            }
        } catch {
            if current == nil { try? await flowseal.stop() }
            status = error.localizedDescription
        }
    }

    func toggleConnection() {
        if active != nil {
            perform("Отключение") {
                do { try await self.disconnect(); self.status = "Подключение выключено." }
                catch { self.status = error.localizedDescription }
            }
        } else if let selected = best ?? defaultStrategy {
            choose(selected)
        } else {
            status = "Сначала установите ZapretMac в настройках."
        }
    }

    func choose(_ strategy: Strategy) {
        perform("Запуск Flowseal") { await self.safeConnect(strategy) }
    }

    private func safeConnect(_ strategy: Strategy) async {
        do {
            try await connect(strategy)
            status = "Flowseal работает · Discord и YouTube"
        } catch {
            if (try? await flowseal.running()) != true { active = nil }
            status = error.localizedDescription
        }
    }

    private func connect(_ strategy: Strategy) async throws {
        guard let tag = Product.engine.installedTag else { throw AppError("Сначала установите ZapretMac.") }
        try legacyProxy.restore()
        try await flowseal.activate(tag: tag, strategy: strategy, ipset: ipsetMode,
                                   exclusions: checkedDomains(preferences.excludedDomains))
        active = strategy
        failures = 0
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
        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 32_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.healthCheck()
            }
        }
    }

    private func healthCheck() async {
        guard let active, canAct else { return }
        let running = (try? await flowseal.running()) == true
        guard canAct, self.active == active else { return }
        guard preferences.recoverConnection else {
            if !running {
                self.active = nil
                status = "Движок Flowseal остановился."
            }
            return
        }
        let passed = running ? await Engine.check(targets: Engine.discordTargets) : []
        guard canAct, self.active == active else { return }
        if passed.contains(where: { $0.milliseconds != nil }) { failures = 0; return }
        failures += 1
        guard !running || failures >= 2 else { return }
        guard Date().timeIntervalSince(lastRecovery) > 90 else { return }
        lastRecovery = Date()
        work = "Восстановление связи"
        defer { work = nil }
        let fallback = ranked.first(where: { $0.id != active.id && $0.passed > 0 })
            .flatMap { result in strategies.first { $0.id == result.id } }
        await safeConnect(fallback ?? active)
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
        try await disconnect()
        await flowseal.close()
        try await telegram.stop()
        monitoring?.cancel()
    }
}
