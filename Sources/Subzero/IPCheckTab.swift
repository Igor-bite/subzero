import SubzeroCore
import SubzeroEngine
import SubzeroSystem
import SwiftUI

/// «Проверка IP»: the last check service by service, the verdict and what it rests on.
struct IPCheckTab: View {
    let engine: GuardEngine

    var body: some View {
        let snapshot = engine.snapshot
        let rows = snapshot.map { IPCheckTexts.rows($0, rules: engine.config.allowRules) } ?? []
        Form {
            Section {
                summary(snapshot)
            } header: {
                Label { Text("Последняя проверка") } icon: { IconTile(symbol: "checklist", color: .cyan) }
            }

            Section {
                ForEach(snapshot.map { IPCheckTexts.tieNotes($0, checkIPv6: engine.config.checkIPv6) } ?? [], id: \.self) { note in
                    Label(note, systemImage: "equal.circle").foregroundStyle(Palette.warning)
                }
                if rows.isEmpty {
                    Text(snapshot == nil ? "Проверки ещё не было." : "Ответов сервисов нет.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { ServiceRowView(row: $0) }
            } header: {
                Label { Text("Сервисы") } icon: { IconTile(symbol: "server.rack", color: .indigo) }
            } footer: {
                Text("IPv4: нужно \(engine.config.minAgree) из \(IPProbe.ipv4Services.count) ответов (настраивается в «Поведении»). "
                    + "Если сервисы называют разные адреса, считаются все ответы вместе, и разрешён должен быть каждый названный адрес: "
                    + "тогда программы работают, а Subzero предупреждает; хоть один не разрешён или страна неизвестна — блокировка. "
                    + "IPv6: то же правило для разных адресов, но число ответов не учитывается — хватает одного.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                dnsRow(snapshot)
            } header: {
                Label { Text("DNS") } icon: { IconTile(symbol: "drop.fill", color: .cyan) }
            } footer: {
                Text("Резолвер определяется через \(IPProbe.dnsWhoamiHost); что делать при утечке — в «Поведении».")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// The verdict with the address shown as current (it stays put while services keep disagreeing).
    private var shownVerdict: Verdict? {
        if case .allowed(let ip?) = engine.verdict { return .allowed(engine.currentIP ?? ip) }
        return engine.verdict
    }

    @ViewBuilder
    private func summary(_ snapshot: NetworkSnapshot?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(engine.lastCheck.map { "Проверено в \($0.formatted(date: .omitted, time: .standard))" } ?? "Ещё не проверялось")
                    .font(.caption).foregroundStyle(.secondary)
                Text(IPCheckTexts.verdict(shownVerdict, countries: snapshot?.countries ?? [:]))
                    .foregroundStyle(engine.verdict?.isAllowed == false ? Palette.danger : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer()
            Button {
                Task { await engine.checkNow() }
            } label: {
                if engine.isChecking {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Проверить сейчас", systemImage: "arrow.clockwise")
                }
            }
            .disabled(engine.isChecking)
        }
        if let warning = engine.ipWarning {
            Label {
                Text(IPCheckTexts.allowedDisagreement(warning)).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(Palette.warning)
        }
        if engine.verdict?.isAllowed == false, let snapshot {
            ForEach(IPCheckTexts.culprits(snapshot, rules: engine.config.allowRules, checkIPv6: engine.config.checkIPv6), id: \.self) { line in
                Label {
                    Text(line).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } icon: {
                    Image(systemName: "xmark.octagon.fill")
                }
                .foregroundStyle(Palette.danger)
            }
        }
    }

    private func dnsRow(_ snapshot: NetworkSnapshot?) -> some View {
        let checked = engine.config.policySettings.needsDNS
        let resolver = snapshot?.dnsResolver
        let finding = engine.dnsFinding
        let country = resolver.flatMap { snapshot?.countries[$0] }
        let color: Color = !checked || resolver == nil || (finding == nil && country == nil) ? .gray : finding == nil ? Palette.running
            : finding?.action.stops == true ? Palette.danger : Palette.warning
        return HStack(spacing: 10) {
            StatusDot(color: color)
            VStack(alignment: .leading, spacing: 1) {
                Text("Резолвер DNS")
                Text(IPCheckTexts.dnsStatus(checked: checked, resolver: resolver, country: country, finding: finding))
                    .font(.caption).foregroundStyle(color == .gray ? .secondary : color)
            }
            Spacer()
            if let resolver {
                Text(resolver.description).font(.body.monospaced()).textSelection(.enabled)
            }
            if let country {
                Text("\(CountryInfo.flag(country)) \(country)")
            }
        }
    }
}

private struct ServiceRowView: View {
    let row: IPCheckTexts.ServiceRow

    private var color: Color {
        switch row.allowed {
        case nil: .gray
        case true?: row.differs ? Palette.warning : Palette.running
        case false?: Palette.danger
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(color: color)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.service).lineLimit(1)
                Text(row.family).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) {
                    if row.failed {
                        Text(row.value).foregroundStyle(.secondary)
                    } else {
                        Text(row.value).font(.body.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    if let country = row.country {
                        Text("\(CountryInfo.flag(country)) \(country)")
                    }
                }
                HStack(spacing: 4) {
                    if row.differs {
                        Badge(text: "не как у большинства", color: Palette.warning, symbol: "arrow.triangle.branch")
                    }
                    switch row.allowed {
                    case true?: Badge(text: "разрешён", color: Palette.running)
                    case false?: Badge(text: "не разрешён", color: Palette.danger)
                    case nil: EmptyView()
                    }
                    Text(row.duration).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }
}
