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
    static let socksPort: UInt16 = 9880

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
    @Published private(set) var services: [NetworkService] = []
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

    private let proxy = SystemProxy()
    private let telegram = TelegramProxy()
    private let login = SMAppService.loginItem(identifier: loginItemID)
    private var engine: RunningEngine?
    private var relay: SocksRelay?
    private var draining: [UInt16: RunningEngine] = [:]
    private var monitoring: Task<Void, Never>?
    private var started = false
    private var failures = 0
    private var lastRecovery = Date.distantPast
    private var telegramObserver: NSObjectProtocol?
    private let historyFile = Storage.directory.appendingPathComponent("test-history.json")

    private(set) var relaunching = false
    let trayLaunch = ProcessInfo.processInfo.arguments.contains("--tray")

    var ranked: [StrategyResult] { Engine.rank(history?.results ?? []) }
    var best: Strategy? {
        guard let first = ranked.first(where: { $0.passed > 0 }) else { return nil }
        return Strategy.all.first { $0.id == first.id }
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
        refreshServices()
        refreshLogin()
        telegramSettings = (try? TelegramProxy.settings()) ?? TelegramSettings()
        telegram.onOpenFailed = { [weak self] in self?.telegramStatus = "Не удалось открыть Telegram." }
        telegramObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncTelegram() }
        }
    }

    func refreshServices() { services = SystemProxy.services() }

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
            try proxy.restore()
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

        if Product.engine.installedTag != nil {
            status = "Готово к подключению."
            if preferences.testAtLaunch || preferences.connectAtLaunch && best == nil {
                await runTest(full: false)
            }
            if preferences.connectAtLaunch { await safeConnect(best ?? Strategy.all[0]) }
        } else {
            status = "Не удалось подготовить tpws. Откройте настройки, чтобы повторить проверку."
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
                    throw AppError("Выключите SOCKS и TG WS Proxy перед перезапуском приложения.")
                }
                try await Releases.installApplication(release, inMenu: trayLaunch || NSApp.windows.allSatisfy { !$0.isVisible })
                relaunching = true
                NSApp.terminate(nil)
                return
            }
            if product == .engine {
                // A live process and its streams keep the old executable loaded until the next switch.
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
        guard let tag = Product.engine.installedTag else { status = "Сначала установите tpws."; return }
        do {
            let exclusions = try checkedDomains(preferences.excludedDomains)
            let network = SystemProxy.primaryServiceID ?? ""
            let cache = history.flatMap {
                $0.tag == tag && $0.network == network && $0.exclusions == exclusions ? $0 : nil
            }
            let candidates: [Strategy]
            if !full, let cache {
                let leaders = Engine.rank(cache.results).filter { $0.passed > 0 }.prefix(3).map(\.id)
                let picked = leaders.compactMap { id in Strategy.all.first { $0.id == id } }
                candidates = picked.isEmpty ? Array(Strategy.all.prefix(3)) : picked
            } else {
                candidates = full ? Strategy.all : Array(Strategy.all.prefix(3))
            }
            var results = try await run(candidates, exclusions: exclusions)
            if !full, results.allSatisfy({ $0.passed == 0 }) {
                let remaining = Strategy.all.filter { !candidates.contains($0) }
                results += try await run(remaining, exclusions: exclusions)
            }
            guard network == SystemProxy.primaryServiceID ?? "", exclusions == (try? checkedDomains(preferences.excludedDomains)),
                  tag == Product.engine.installedTag else {
                status = "Сеть или фильтры изменились во время теста. Запустите его ещё раз."
                return
            }
            let report = TestHistory(tag: tag, network: network, exclusions: exclusions, date: Date(), results: results)
            try Storage.write(report, to: historyFile)
            history = report
            status = best == nil ? "Ни одна проверенная стратегия не получила ответ." : "Проверка завершена."
        } catch {
            status = error.localizedDescription
        }
    }

    private func run(_ strategies: [Strategy], exclusions: [String]) async throws -> [StrategyResult] {
        var completed: [StrategyResult] = []
        for strategy in strategies {
            try Task.checkCancellation()
            work = "Проверка «\(strategy.title)»"
            do {
                let process = try RunningEngine(executable: Product.engine.executable, strategy: strategy, exclusions: exclusions)
                defer { process.stop() }
                try await process.ready()
                let result = await Engine.check(port: process.port, targets: Engine.targets)
                completed.append(.init(id: strategy.id, targets: result))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                completed.append(.init(id: strategy.id, error: error.localizedDescription))
            }
        }
        return completed
    }

    func toggleConnection() {
        if active != nil {
            perform("Отключение") {
                do { try self.disconnect(); self.status = "Подключение выключено." }
                catch { self.status = error.localizedDescription }
            }
        } else {
            choose(best ?? Strategy.all[0])
        }
    }

    func choose(_ strategy: Strategy) {
        perform("Подключение") { await self.safeConnect(strategy) }
    }

    private func safeConnect(_ strategy: Strategy) async {
        do {
            try await connect(strategy)
            status = "SOCKS5 · 127.0.0.1:\(Self.socksPort)"
        } catch {
            status = error.localizedDescription
        }
    }

    private func connect(_ strategy: Strategy, applySystem: Bool = true) async throws {
        guard Product.engine.installedTag != nil else { throw AppError("Сначала установите tpws.") }
        let process = try RunningEngine(executable: Product.engine.executable, strategy: strategy,
                                        exclusions: checkedDomains(preferences.excludedDomains))
        do {
            try await process.ready()
            if let relay, let previous = engine {
                let previousPort = previous.port
                draining[previousPort] = previous
                relay.switchBackend(to: process.port) { [weak self] in
                    Task { @MainActor in self?.draining.removeValue(forKey: previousPort)?.stop() }
                }
            } else {
                let newRelay = try SocksRelay(backendPort: process.port, port: Self.socksPort)
                do {
                    try await newRelay.start()
                    if applySystem && preferences.useSystemProxy {
                        let id = preferences.networkServiceID.isEmpty
                            ? SystemProxy.primaryServiceID : preferences.networkServiceID
                        guard let id else { throw AppError("Сетевой интерфейс не найден.") }
                        try proxy.enable(on: id, port: Self.socksPort)
                    }
                } catch {
                    try? proxy.restore()
                    newRelay.stop()
                    throw error
                }
                relay = newRelay
            }
            engine = process
            active = strategy
            failures = 0
        } catch {
            process.stop()
            throw error
        }
    }

    func disconnect() throws {
        try proxy.restore()
        relay?.stop()
        relay = nil
        engine?.stop()
        engine = nil
        for process in draining.values { process.stop() }
        draining.removeAll()
        active = nil
    }

    func restoreProxy() {
        perform("Восстановление SOCKS") {
            do { try self.disconnect(); self.status = "Прежние настройки SOCKS восстановлены." }
            catch { self.status = error.localizedDescription }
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
        guard let active, let engine, canAct, preferences.recoverConnection else { return }
        let passed = engine.isRunning ? await Engine.check(port: engine.port, targets: Engine.discordTargets) : []
        guard canAct, self.engine === engine else { return }
        if passed.contains(where: { $0.milliseconds != nil }) { failures = 0; return }
        failures += 1
        guard (!engine.isRunning || failures >= 2), Date().timeIntervalSince(lastRecovery) > 90 else { return }
        lastRecovery = Date()
        work = "Восстановление связи"
        defer { work = nil }
        do {
            let exclusions = try checkedDomains(preferences.excludedDomains)
            let cached = ranked.compactMap { result in Strategy.all.first { $0.id == result.id } }
            let others = (cached + Strategy.all).filter { $0 != active }
            var tested: Set<String> = []
            for candidate in others where tested.count < 3 && tested.insert(candidate.id).inserted {
                let trial = try RunningEngine(executable: Product.engine.executable, strategy: candidate, exclusions: exclusions)
                defer { trial.stop() }
                try await trial.ready()
                let result = await Engine.check(port: trial.port, targets: Engine.discordTargets)
                if result.contains(where: { $0.milliseconds != nil }) {
                    try await connect(candidate)
                    status = "Связь восстановлена · \(candidate.title)"
                    return
                }
            }
            if !engine.isRunning {
                try await connect(active)
                status = "tpws перезапущен."
            }
        } catch {
            status = "Восстановление связи. " + error.localizedDescription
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
        try disconnect()
        try await telegram.stop()
        monitoring?.cancel()
    }
}
