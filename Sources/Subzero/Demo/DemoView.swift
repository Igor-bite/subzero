#if DEBUG
import Darwin
import SubzeroCore
import SubzeroEngine
import SwiftUI

extension DemoWorld.Internet {
    var title: String {
        switch self {
        case .vpn: "VPN работает"
        case .foreign: "Чужой IP"
        case .offline: "Нет интернета"
        case .split: "Сервисы видят разные IP"
        case .dnsLeak: "Утечка DNS"
        }
    }

    var caption: String {
        switch self {
        case .vpn: "IP в Нидерландах, он разрешён."
        case .foreign: "IP в России: программы замёрзнут, а через минуту закроются."
        case .offline: "Ни один сервис не отвечает: программы замёрзнут, а через минуту закроются."
        case .split: "Два адреса, оба разрешены: только предупреждение."
        case .dnsLeak: "IP в порядке, а резолвер DNS в России: предупреждение."
        }
    }
}

/// The demo's control panel: makes things happen in the made-up world and shows what Subzero would have done.
struct DemoView: View {
    static let title = "Subzero — демо"

    let stage: DemoStage

    var body: some View {
        Form {
            Section {
                Label {
                    Text("Система ненастоящая: программы, сеть и расширение живут только в памяти. Subzero здесь ничего не замораживает на этом Mac. Настройки забываются при выходе.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    IconTile(symbol: "theatermasks.fill", color: .purple)
                }
            }

            Section("Проверка IP") {
                Picker("", selection: Binding(get: { stage.internet }, set: { stage.setInternet($0) })) {
                    ForEach(DemoWorld.Internet.allCases) { internet in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(internet.title)
                            caption(internet.caption)
                        }
                        .tag(internet)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            Section {
                action("Соединение мимо VPN", "Хост известен сразу.", "Создать") { stage.leak(named: true) }
                    .disabled(!stage.canConnect)
                action("Мимо VPN по адресу", "Уведомление придёт с адресом, имя узнаётся чуть позже.", "Создать") { stage.leak(named: false) }
                    .disabled(!stage.canConnect)
                action("Новый путь", "Через VPN, но не той дорогой, что проверка IP.", "Создать") { stage.newPath() }
                    .disabled(!stage.canConnect)
                action("Другая сеть Wi-Fi", "Путь проверяется заново, пометки у каждой сети свои.", "Сменить") { stage.changeNetwork() }
                Toggle(isOn: Binding(get: { stage.proxyClientRuns }, set: { stage.setProxyClient(running: $0) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Запущен sing-box")
                        caption("VPN-клиент со своим TUN. Уведомление — одно на сеть.")
                    }
                }
            } header: {
                Text("Соединения и сеть")
            } footer: {
                Text(stage.canConnect
                    ? "Программы ходят по очереди. Реакция на «мимо VPN» — в «Мониторинге трафика»."
                    : "Все программы заморожены или закрыты — соединения открывать некому.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Программы") {
                ForEach(stage.engine.controlledApps.filter { app in DemoWorld.apps.contains { $0.rule.id == app.id } }) { app in
                    HStack {
                        Text(app.name)
                        Spacer()
                        AppStateBadge(app: app)
                    }
                }
                action("Запустить заново", "Все три, с чистыми соединениями.", "Запустить") { stage.relaunchApps() }
            }

            Section {
                if stage.signals.isEmpty {
                    Text("Пока ничего.").foregroundStyle(.secondary)
                }
                ForEach(stage.signals) { line in
                    HStack(alignment: .firstTextBaseline) {
                        Text(line.at.formatted(date: .omitted, time: .standard)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text("\(Self.verb(line.signal)): \(line.apps.joined(separator: ", "))")
                    }
                }
            } header: {
                Text("Что Subzero сделал бы с программами")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.06, green: 0.08, blue: 0.15))
        .frame(minWidth: 460, minHeight: 560)
        .environment(\.colorScheme, .dark)
        .tint(Arcade.ice)
    }

    static func verb(_ signal: Int32) -> String {
        switch signal {
        case SIGSTOP: "Заморозил"
        case SIGCONT: "Разморозил"
        case SIGKILL: "Закрыл"
        default: "Сигнал \(signal)"
        }
    }

    private func action(_ title: String, _ text: String, _ button: String, perform: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                caption(text)
            }
            Spacer()
            Button(button, action: perform)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// The panel's window. Plain AppKit: a SwiftUI scene can't be left out of the real app.
@MainActor
final class DemoPanel {
    static let shared = DemoPanel()
    let stage = DemoStage()
    private lazy var window = makeWindow()

    func show() {
        DockPolicy.showIcon()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: DemoView(stage: stage)))
        window.identifier = NSUserInterfaceItemIdentifier(DemoMode.panelID)
        window.title = DemoView.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 480, height: 760))
        window.center()
        return window
    }
}
#endif
