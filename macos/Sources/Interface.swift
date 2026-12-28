import AppKit
import SwiftUI

struct Palette {
    let light: Bool
    let accent: Color

    init(_ prefs: Preferences) {
        light = prefs.light
        accent = Color(hue: prefs.hue, saturation: prefs.saturation, brightness: prefs.brightness)
    }

    var ink: Color { light ? Color(rgb: 0x26221F) : Color(rgb: 0xFAF8F8) }
    var muted: Color { light ? Color(rgb: 0x59504B) : Color(rgb: 0xB1AFBA) }
    var quiet: Color { light ? Color(rgb: 0x6F625B) : Color(rgb: 0xA29FAB) }
    var background: Color { light ? Color(rgb: 0xF5EDE0) : Color(rgb: 0x151518) }
    var rail: Color { light ? Color(rgb: 0xEEE5D7) : Color(rgb: 0x19191D) }
    var surface: Color { light ? Color(rgb: 0xFFF9EF) : Color(rgb: 0x1F1F24) }
    var field: Color { light ? Color(rgb: 0xFCF4E9) : Color(rgb: 0x18181C) }
    var hover: Color { light ? Color(rgb: 0xF3E8D9) : Color(rgb: 0x292930) }
    var stroke: Color { light ? Color(rgb: 0xDCD0BF) : Color(rgb: 0x34343C) }
    var good: Color { light ? Color(rgb: 0x287A56) : Color(rgb: 0x85D5AB) }

    var accentText: Color {
        accent.mix(with: light ? .black : .white, by: light ? 0.33 : 0.16)
    }

    var accentInk: Color {
        guard let rgb = NSColor(accent).usingColorSpace(.deviceRGB) else { return .white }
        let linear: (CGFloat) -> CGFloat = { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        let luma = 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        return luma >= 0.179 ? Color(rgb: 0x171217) : .white
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double(rgb >> 16 & 255) / 255, green: Double(rgb >> 8 & 255) / 255, blue: Double(rgb & 255) / 255)
    }

    func mix(with other: Color, by fraction: CGFloat) -> Color {
        guard let lhs = NSColor(self).usingColorSpace(.deviceRGB),
              let rhs = NSColor(other).usingColorSpace(.deviceRGB),
              let mixed = lhs.blended(withFraction: fraction, of: rhs) else { return self }
        return Color(nsColor: mixed)
    }
}

struct ActionStyle: ButtonStyle {
    let palette: Palette
    var emphasized = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(emphasized ? palette.accentInk : palette.ink)
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background(emphasized ? palette.accent : palette.field, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.stroke.opacity(emphasized ? 0 : 1)))
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}

// Keep hints inside the window so they follow the app palette even when macOS uses
// the opposite appearance. The overlay never intercepts a click or scroll.
private struct Hint: PreferenceKey {
    struct Item {
        let bounds: Anchor<CGRect>
        let text: String
    }
    static let defaultValue: Item? = nil
    static func reduce(value: inout Item?, nextValue: () -> Item?) {
        if let next = nextValue() { value = next }
    }
}

private struct ThemedHelp: ViewModifier {
    let text: String
    @State private var hovered = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .accessibilityHint(Text(text))
            .onHover { inside in
                hovered = inside
                if !inside { visible = false }
            }
            .task(id: hovered) {
                guard hovered else { return }
                try? await Task.sleep(nanoseconds: 550_000_000)
                if !Task.isCancelled { visible = true }
            }
            .anchorPreference(key: Hint.self, value: .bounds) { bounds in
                visible && !text.isEmpty ? Hint.Item(bounds: bounds, text: text) : nil
            }
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel

    private var palette: Palette { Palette(model.preferences) }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(palette.stroke).frame(width: 1)
            ZStack(alignment: .bottomTrailing) {
                palette.background
                RadialGradient(colors: [palette.accent.opacity(0.23), palette.accent.opacity(0.07), .clear],
                               center: .topTrailing, startRadius: 0, endRadius: 630)
                    .allowsHitTesting(false)
                Group {
                    switch model.page {
                    case .strategies: strategies
                    case .telegram: telegram
                    case .settings: settings
                    }
                }
                .padding(24)
                if !model.preferences.hideUpdateNotices { notifications }
            }
        }
        .background(palette.background)
        .overlayPreferenceValue(Hint.self) { hint in
            if let hint {
                GeometryReader { proxy in
                    let box = proxy[hint.bounds]
                    let above = box.midY > proxy.size.height / 2
                    Text(hint.text)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 320, alignment: .leading)
                        .padding(11)
                        .background(palette.field, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.stroke))
                        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: above ? .bottomTrailing : .topTrailing)
                        .padding(.trailing, max(12, proxy.size.width - box.maxX))
                        .padding(.top, above ? 0 : box.maxY + 6)
                        .padding(.bottom, above ? proxy.size.height - box.minY + 6 : 0)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .foregroundStyle(palette.ink)
        .tint(palette.accent)
        .preferredColorScheme(palette.light ? .light : .dark)
        .frame(minWidth: 840, minHeight: 620)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.path")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(palette.accentInk)
                    .frame(width: 34, height: 34)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text(appName).font(.system(size: 15, weight: .bold))
            }
            .padding(.top, 38)
            .padding(.bottom, 24)
            .padding(.leading, 7)

            navigation(.strategies, "chart.bar.xaxis")
            navigation(.telegram, "paperplane")
            navigation(.settings, "slider.horizontal.3")
            Spacer()
            Rectangle().fill(palette.stroke).frame(height: 1)
            HStack {
                Text("Flowseal · ZapretMac")
                Spacer()
                Text(model.engineVersion).foregroundStyle(palette.ink)
            }
            .padding(.top, 5)
            Text("macOS").foregroundStyle(palette.quiet)
        }
        .font(.system(size: 12))
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .frame(width: 204)
        .background(palette.rail)
    }

    private func navigation(_ page: AppModel.Page, _ icon: String) -> some View {
        Button {
            model.page = page
        } label: {
            Label(page.rawValue, systemImage: icon)
                .font(.system(size: 14, weight: model.page == page ? .semibold : .medium))
                .foregroundStyle(model.page == page ? palette.accentText : palette.muted)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(model.page == page ? palette.accent.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(model.page == page ? .isSelected : [])
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 32, weight: .bold))
            .accessibilityAddTraits(.isHeader)
    }

    private var strategies: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    title("Стратегии")
                    if let history = model.history, !model.ranked.isEmpty {
                        Text("Последняя проверка · " + history.date.formatted(date: .abbreviated, time: .shortened))
                            .foregroundStyle(palette.muted)
                    } else {
                        Text("Проверка Discord и YouTube").foregroundStyle(palette.muted)
                    }
                }
                Spacer()
                Button("Полный тест") { model.test(full: true) }
                    .disabled(model.active != nil)
                    .modifier(ThemedHelp(text: "Полный тест переключает стратегии. Запускайте его между звонками."))
                Button { model.test(full: false) } label: {
                    Label(model.active == nil ? "Тест лучшего" : "Проверить связь", systemImage: "waveform.path")
                }
            }
            .buttonStyle(ActionStyle(palette: palette))
            .disabled(!model.canAct)
            hero
            table
            status(model.work ?? model.status)
        }
        .padding(.top, 11)
    }

    private var hero: some View {
        let strategy = model.selected
        let result = model.ranked.first { $0.id == strategy?.id }
        return HStack {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle().fill(model.active == nil ? palette.quiet : palette.good).frame(width: 8, height: 8)
                    Text(model.active == nil ? "Отключено" : "Подключено").font(.system(size: 13, weight: .semibold))
                }
                Text(strategy?.title ?? "ZapretMac").font(.system(size: 25, weight: .bold))
                if let result, result.passed > 0, let latency = result.latency {
                    Text("\(result.passed) из \(Engine.targets.count) целей · \(latency) мс")
                        .foregroundStyle(palette.muted)
                } else {
                    Text(strategy == nil ? "Загрузка официальных стратегий Flowseal." :
                         model.active == nil ? "Проверьте стратегии, чтобы выбрать лучшую." : "Сетевой движок Flowseal включён.")
                        .foregroundStyle(palette.muted)
                }
            }
            Spacer()
            Button(model.active == nil ? "Включить" : "Выключить") { model.toggleConnection() }
                .buttonStyle(ActionStyle(palette: palette, emphasized: true))
                .disabled(!model.canAct)
        }
        .padding(21)
        .background(
            LinearGradient(colors: [palette.surface, palette.accent.mix(with: palette.surface, by: 0.78)],
                           startPoint: .leading, endPoint: .trailing),
            in: RoundedRectangle(cornerRadius: 16)
        )
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(palette.stroke))
    }

    private var table: some View {
        let ranking = model.ranked
        let bestID = model.best?.id
        let selectedID = model.active == nil ? model.manual?.id : nil
        let report = Dictionary(uniqueKeysWithValues: ranking.map { ($0.id, $0) })
        let rows = ranking.compactMap { result in model.strategies.first { $0.id == result.id } }
            + model.strategies.filter { report[$0.id] == nil }
        return VStack(spacing: 0) {
            HStack {
                Text("№").frame(width: 28, alignment: .leading)
                Text("Стратегия").frame(maxWidth: .infinity, alignment: .leading)
                Text("Цели").frame(width: 55, alignment: .leading)
                Text("Задержка").frame(width: 80, alignment: .leading)
                Color.clear.frame(width: 28, height: 1)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(palette.muted)
            .padding(.horizontal, 17)
            .padding(.vertical, 13)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, strategy in
                        StrategyRow(number: index + 1, strategy: strategy, result: report[strategy.id],
                                    best: bestID == strategy.id, active: model.active?.id == strategy.id,
                                    selected: selectedID == strategy.id, palette: palette, enabled: model.canAct) { model.choose(strategy) }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(palette.stroke))
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("Настройки").padding(.top, 11)
            ScrollView {
                VStack(spacing: 13) {
                    group("Оформление") {
                        lineToggle("Светлая тема", binding: $model.preferences.light)
                        Divider().overlay(palette.stroke)
                        Text("Акцентный цвет").fontWeight(.semibold)
                        HStack(spacing: 21) {
                            AccentWheel(hue: $model.preferences.hue, saturation: $model.preferences.saturation,
                                        brightness: model.preferences.brightness, border: palette.stroke)
                                .frame(width: 132, height: 132)
                            VStack(alignment: .leading, spacing: 8) {
                                RoundedRectangle(cornerRadius: 6).fill(palette.accent).frame(height: 24)
                                Text("Яркость").foregroundStyle(palette.muted)
                                Slider(value: $model.preferences.brightness, in: 0.12...1)
                                    .accessibilityLabel("Яркость акцентного цвета")
                            }
                            .frame(maxWidth: 190)
                        }
                    }
                    group("При запуске") {
                        lineToggle("Проверять при автоподключении, если нет рейтинга", binding: $model.preferences.testAtLaunch)
                        lineToggle("Запускать в строке меню при входе в macOS",
                            binding: Binding(get: { model.loginEnabled }, set: model.setLogin))
                        lineToggle("Автоподключение к лучшей стратегии",
                            detail: "Включает запуск в строке меню. При выключенной опции сохраняется ручной выбор.",
                            binding: Binding(get: { model.preferences.connectAtLaunch }, set: model.setAutoconnect))
                        if model.loginPending {
                            Button("Подтвердить в настройках macOS") { model.showLoginItems() }
                        }
                    }
                    group("Обновления и уведомления") {
                        lineToggle("Обновлять Flowseal при запуске", binding: $model.preferences.autoUpdateEngine)
                        lineToggle("Автообновление Zapret_app_Pff через GitHub", binding: $model.preferences.autoUpdateApp)
                        lineToggle("Отключить уведомления об обновлениях", binding: $model.preferences.hideUpdateNotices)
                        HStack {
                            updateButton(.engine)
                            updateButton(.application)
                            Spacer()
                            Text("Версия \(appVersion)").foregroundStyle(palette.muted)
                        }
                    }
                    group("Подключение") {
                        Picker("IPSet", selection: Binding(get: { model.ipsetMode }, set: { model.preferences.ipsetMode = $0 })) {
                            ForEach(IPSetMode.allCases) { mode in Text(mode.title).tag(mode) }
                        }
                        Text("При подключении macOS запрашивает полномочия для системного туннеля.")
                            .foregroundStyle(palette.muted).font(.system(size: 11))
                        lineToggle("Восстанавливать подключение после сбоя",
                            detail: "При остановке движка перезапускается та же стратегия. После сбоя сети запасная стратегия доступна только в автоматическом режиме.",
                            binding: $model.preferences.recoverConnection)
                        Text("Домены-исключения").fontWeight(.semibold)
                        TextField("example.org, example.com", text: $model.preferences.excludedDomains)
                            .textFieldStyle(.roundedBorder)
                    }
                    group("Диагностика") {
                        HStack {
                            Button("Проверить Discord и YouTube") { model.verifyBrowser() }
                                .disabled(!model.canAct)
                            if model.hasLegacyProxy {
                                Button("Восстановить старые настройки прокси") { model.restoreProxy() }
                                    .disabled(!model.canAct)
                            }
                            Button("Открыть папку данных") { NSWorkspace.shared.open(Storage.directory) }
                        }
                    }
                }
                .padding(.bottom, 2)
            }
            status(model.settingsError ?? model.work ?? model.status)
        }
        .buttonStyle(ActionStyle(palette: palette))
    }

    private var telegram: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("TG WS Proxy").padding(.top, 11)
            ScrollView {
                VStack(spacing: 13) {
                    group("Подключение") {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.telegramRunning ? "Прокси включён" : "Прокси выключен")
                                    .font(.system(size: 17, weight: .semibold))
                                Text("Flowseal · \(model.telegramVersion)").foregroundStyle(palette.muted)
                            }
                            Spacer()
                            Button(model.telegramRunning ? "Выключить" : "Включить") { model.telegramToggle() }
                                .buttonStyle(ActionStyle(palette: palette, emphasized: true))
                                .disabled(!model.canAct)
                        }
                        if model.telegramRunning {
                            Button { model.openTelegram() } label: {
                                Label("Подключить в Telegram", systemImage: "paperplane")
                            }
                        }
                    }
                    group("Параметры прокси") {
                        Text("Локальный адрес 127.0.0.1").foregroundStyle(palette.muted)
                        LabeledContent("Порт") {
                            TextField("1443", text: $model.telegramSettings.port).frame(width: 145)
                        }
                        LabeledContent("Секрет MTProto") {
                            HStack {
                                SecureField("Создаётся автоматически", text: $model.telegramSettings.secret)
                                    .frame(width: 178)
                                Button("Сгенерировать") { model.telegramSettings.secret = TelegramProxy.randomSecret() }
                            }
                        }
                        LabeledContent("Центры данных") {
                            TextField("2:149.154.167.220", text: $model.telegramSettings.dataCenters)
                                .frame(width: 255)
                        }
                        lineToggle("Резервный CFProxy", binding: $model.telegramSettings.fallback)
                        lineToggle("HTTP/2 для медиа", binding: $model.telegramSettings.http2)
                        lineToggle("Подробный журнал", binding: $model.telegramSettings.verbose)
                        Button("Сохранить настройки") { model.applyTelegramSettings() }.disabled(!model.canAct)
                    }
                    group("Запуск и обновления") {
                        lineToggle("Запускать TG WS Proxy вместе с приложением",
                            binding: Binding(get: { model.preferences.telegramAtLaunch }, set: model.setTelegramStartup))
                        lineToggle("Автоматически обновлять TG WS Proxy", binding: $model.preferences.autoUpdateTelegram)
                        updateButton(.telegram)
                    }
                }
                .padding(.bottom, 2)
            }
            status(model.work ?? model.telegramStatus)
        }
        .buttonStyle(ActionStyle(palette: palette))
        .textFieldStyle(.roundedBorder)
    }

    private func group<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(name).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.stroke))
    }

    private func lineToggle(_ caption: String, detail: String? = nil, binding: Binding<Bool>) -> some View {
        Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: 3) {
                Text(caption)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(palette.muted) }
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
    }

    private func updateButton(_ product: Product) -> some View {
        let installed = model.versions[product] != nil
        let label = !installed ? "Установить" : model.updates[product] == nil ? "Проверить" : "Обновить"
        return Button("\(label) \(product.title)") {
            if installed && model.updates[product] == nil { model.check(product) }
            else { model.update(product) }
        }
        .disabled(!model.canAct)
    }

    private func status(_ text: String) -> some View {
        HStack(spacing: 7) {
            if model.work != nil { ProgressView().controlSize(.small).scaleEffect(0.68).frame(width: 13, height: 13) }
            Text(text).lineLimit(3).textSelection(.enabled)
        }
        .font(.system(size: 12))
        .foregroundStyle(palette.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var notifications: some View {
        VStack(alignment: .trailing, spacing: 9) {
            ForEach(model.notices) { notice in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(notice.title).font(.system(size: 15, weight: .semibold))
                        Spacer()
                        Button { model.dismiss(notice) } label: {
                            Image(systemName: "xmark").padding(4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Закрыть уведомление")
                    }
                    Text(notice.detail).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                    if notice.update != nil {
                        HStack {
                            if let release = notice.update {
                                Link("Релиз", destination: release.product.releaseURL(release.tag))
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            Spacer()
                            Button("Позже") { model.dismiss(notice) }
                                .buttonStyle(ActionStyle(palette: palette))
                            Button("Обновить") { model.update(notice.product) }
                                .buttonStyle(ActionStyle(palette: palette, emphasized: true))
                                .disabled(!model.canAct)
                        }
                    }
                }
                .padding(15)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 13))
                .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(palette.stroke))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(width: 340)
        .padding(.trailing, 27)
        .padding(.bottom, 43)
        .animation(.easeInOut(duration: 0.22), value: model.notices.map(\.id))
    }
}

private struct StrategyRow: View {
    let number: Int
    let strategy: Strategy
    let result: StrategyResult?
    let best: Bool
    let active: Bool
    let selected: Bool
    let palette: Palette
    let enabled: Bool
    let connect: () -> Void
    @State private var hovered = false

    private var hint: String {
        if let error = result?.error, !error.isEmpty { return error }
        if let targets = result?.targets, !targets.isEmpty {
            return targets.map { "\($0.target)  \($0.status)" }.joined(separator: "\n")
        }
        return (active ? "Подключено · " : "Подключить ") + strategy.title
    }

    var body: some View {
        Button(action: connect) {
            HStack {
                Text(result == nil ? "—" : String(number)).monospacedDigit().foregroundStyle(palette.quiet)
                    .frame(width: 28, alignment: .leading)
                HStack(spacing: 7) {
                    Text(strategy.title).fontWeight(.semibold).lineLimit(1)
                    if active || selected || best {
                        Text(active ? "Активна" : selected ? "Выбрана" : "Лучшая")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(active ? palette.good : palette.accentText)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(result.map { $0.error == nil ? "\($0.passed)/\(Engine.targets.count)" : "Ошибка" } ?? "—")
                    .frame(width: 55, alignment: .leading)
                    .foregroundStyle(palette.muted)
                Text(result?.latency.map { "\($0) мс" } ?? "—")
                    .frame(width: 80, alignment: .leading)
                    .foregroundStyle(palette.muted)
                Image(systemName: active ? "checkmark" : "arrow.right")
                    .fontWeight(.semibold).foregroundStyle(active ? palette.good : palette.accentText)
                    .frame(width: 27, height: 26)
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 42)
            .background(best ? palette.accent.opacity(0.16) : hovered && enabled ? palette.hover : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(active ? palette.accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled || active)
        .accessibilityLabel((active ? "Подключено · " : "Подключить ") + strategy.title)
        .onHover { hovered = $0 }
        .modifier(ThemedHelp(text: hint))
    }
}

private struct AccentWheel: View {
    @Binding var hue: Double
    @Binding var saturation: Double
    let brightness: Double
    let border: Color

    var body: some View {
        GeometryReader { geometry in
            let radius = min(geometry.size.width, geometry.size.height) / 2
            let selection = Color(hue: hue, saturation: saturation, brightness: brightness)
            ZStack {
                Circle().fill(AngularGradient(colors: [Color.red, .yellow, .green, .cyan, .blue, .magentaEquivalent, .red],
                                               center: .center))
                Circle().fill(RadialGradient(colors: [.white, .clear], center: .center, startRadius: 0, endRadius: radius))
                Circle().strokeBorder(border)
                Circle().fill(selection)
                    .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.45), radius: 2)
                    .frame(width: 14, height: 14)
                    .position(x: radius + cos(hue * 2 * .pi) * radius * saturation,
                              y: radius + sin(hue * 2 * .pi) * radius * saturation)
            }
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged {
                let x = $0.location.x - radius
                let y = $0.location.y - radius
                hue = (atan2(y, x) / (2 * .pi) + 1).truncatingRemainder(dividingBy: 1)
                saturation = min(1, sqrt(x * x + y * y) / radius)
            })
            .accessibilityLabel("Круговая палитра акцентного цвета")
            .accessibilityAdjustableAction {
                switch $0 {
                case .increment: hue = (hue + 0.04).truncatingRemainder(dividingBy: 1)
                case .decrement: hue = (hue + 0.96).truncatingRemainder(dividingBy: 1)
                @unknown default: break
                }
            }
        }
    }
}

private extension Color {
    static let magentaEquivalent = Color(hue: 5.0 / 6, saturation: 1, brightness: 1)
}
