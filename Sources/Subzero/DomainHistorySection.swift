import AppKit
import SubzeroCore
import SubzeroEngine
import SwiftUI

/// The domain history as the section shows it: one group per app, rules in their order, then
/// groups of removed rules by name.
enum DomainHistoryList {
    struct Group: Identifiable, Equatable {
        let id: UUID
        /// The rule's current name, or the stored one for a removed rule.
        let name: String
        let title: String
        /// At least one of its domains went around the VPN or was dropped.
        let wentAround: Bool
        /// Open: expanded by the user, or anything is searched for.
        let isOpen: Bool
        /// Latest first, only those matching the search; empty for a closed group (not worth sorting).
        let rows: [AppDomains.Row]
    }

    /// Groups with domains; while searching, only those with a domain containing `query`.
    /// `allowance` gives what each app may send around the VPN now: a domain all of whose trips around
    /// it are allowed does not mark its group (nil: every trip around counts, as for a removed rule).
    static func groups(
        _ history: DomainHistory, rules: [AppRule], query: String, expanded: Set<UUID>,
        allowance: (UUID) -> AroundAllowance? = { _ in nil }
    ) -> [Group] {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let current = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let order = Dictionary(rules.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return history.apps
            .compactMap { id, app -> (Int, Group)? in
                guard !app.domains.isEmpty else { return nil }
                let isOpen = searching || expanded.contains(id)
                let rows = isOpen ? app.rows(matching: query) : []
                if searching, rows.isEmpty { return nil }
                let rule = current[id]
                let name = rule?.name ?? app.name
                let title = RouteTexts.domainGroupTitle(name, count: app.domains.count, removed: rule == nil)
                return (order[id] ?? Int.max, Group(
                    id: id, name: name, title: title, wentAround: app.wentAround(beyond: rule.flatMap { _ in allowance(id) }),
                    isOpen: isOpen, rows: rows
                ))
            }
            .sorted { ($0.0, $0.1.name, $0.1.id.uuidString) < ($1.0, $1.1.name, $1.1.id.uuidString) }
            .map(\.1)
    }

    /// What a process rule for this row would cover: the domain as an exact name (or the single address
    /// of a connection around the VPN), and the processes that connected to it, by name. Nil for a reverse
    /// DNS name (it never matches a rule), a local address, or a row no process name was kept for.
    static func ruleTarget(_ row: AppDomains.Row) -> (destination: RouteAllowEntry, processes: [String])? {
        guard !row.record.isHint, let entry = RouteAllowEntry(parsing: row.domain),
              entry.kind == .domain || (entry.kind == .network && !row.record.local),
              !row.record.processes.isEmpty
        else { return nil }
        let processes = row.record.processes.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return (entry, processes)
    }
}

/// «Домены программ»: names each protected app connected to, kept until the user clears them.
struct DomainHistorySection: View {
    let engine: GuardEngine
    @Binding var query: String
    @Binding var expanded: Set<UUID>
    let lit: RoutePlace?
    @State private var clearing: DomainHistoryList.Group?
    @State private var clearingAll = false

    var body: some View {
        let history = engine.domainHistory
        let config = engine.config
        let groups = DomainHistoryList.groups(
            history, rules: config.apps, query: query, expanded: expanded, allowance: { config.aroundAllowance(app: $0) })
        Section {
            if let notice = RouteTexts.domainsFileNotice(engine.domainHistoryStatus) {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let caption = RouteTexts.domainsCaption(filter: engine.filterState, monitor: engine.config.routeMonitor) {
                Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if history.apps.values.allSatisfy(\.domains.isEmpty) {
                Text(RouteTexts.domainsEmpty).foregroundStyle(.secondary)
            } else {
                TextField("Поиск", text: $query, prompt: Text("Поиск по доменам и процессам"))
                if groups.isEmpty {
                    Text(RouteTexts.domainsNoMatch).foregroundStyle(.secondary)
                }
                ForEach(groups) { group in
                    let isExpanded = expansion(of: group)
                    DisclosureGroup(isExpanded: isExpanded) {
                        // Relative times move on even when nothing new comes in.
                        TimelineView(.everyMinute) { context in
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(group.rows.enumerated()), id: \.element.domain) { index, row in
                                    if index > 0 { Divider() }
                                    DomainRow(row: row, now: context.date, allowed: allowed(row, in: group.id)) {
                                        ruleButton(for: row)
                                    }
                                    .padding(.vertical, 4)
                                    .padding(.horizontal, 6)
                                    // The disclosure group clips its content at the sides.
                                    .spotlight(.domain(app: group.id, name: row.domain), lit: lit, outset: 0)
                                    .padding(.vertical, 3)
                                }
                            }
                        }
                        HStack {
                            Spacer()
                            Button("Скопировать") { copy(group.id) }
                            Button("Очистить…", role: .destructive) { clearing = group }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(group.title)
                            if group.wentAround { DomainsAroundMark(help: DomainsAroundMark.groupHelp) }
                        }
                        .togglesOnTap(isExpanded)
                        .spotlight(.domainGroup(group.id), lit: lit)
                    }
                }
                HStack {
                    Spacer()
                    Button("Очистить всю историю…", role: .destructive) { clearingAll = true }
                }
            }
        } header: {
            Label { Text(RouteTexts.domainsTitle) } icon: { IconTile(symbol: "globe", color: .blue) }
                .id(RoutePlace.domains)
        } footer: {
            Text("История хранится, пока вы её не очистите. Соединение считается один раз, сколько бы его ни было видно, пока оно не пропадёт дольше чем на 10 минут. \(RouteTexts.localExplanationHint)")
                .font(.caption).foregroundStyle(.secondary)
        }
        .confirmationDialog(
            clearing.map { RouteTexts.clearDomainsTitle(app: $0.name) } ?? "",
            isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } })
        ) {
            Button("Очистить", role: .destructive) {
                if let clearing { engine.clearDomainHistory(app: clearing.id) }
                clearing = nil
            }
        } message: {
            Text(RouteTexts.clearDomainsMessage)
        }
        .confirmationDialog(RouteTexts.clearAllDomainsTitle, isPresented: $clearingAll) {
            Button("Очистить", role: .destructive) { engine.clearDomainHistory(app: nil) }
        } message: {
            Text(RouteTexts.clearDomainsMessage)
        }
    }

    /// Its trips around the VPN are all allowed now (by a list or a «Разрешить» rule); false for a removed rule.
    private func allowed(_ row: AppDomains.Row, in app: UUID) -> Bool {
        guard row.record.wentAround, engine.config.apps.contains(where: { $0.id == app }) else { return false }
        return !row.record.wentAround(beyond: engine.config.aroundAllowance(app: app), name: row.domain)
    }

    /// «Правило» for a domain some process name was kept for.
    @ViewBuilder
    private func ruleButton(for row: AppDomains.Row) -> some View {
        if let target = DomainHistoryList.ruleTarget(row) {
            ProcessRuleButton(
                domain: row.domain, destination: target.destination, processes: target.processes,
                rules: engine.config.routeProcessRules
            ) { process, action in
                engine.setProcessRule(process: process, destination: target.destination, action: action)
            }
        }
    }

    /// Collapsed by default; a search opens every group it finds something in.
    private func expansion(of group: DomainHistoryList.Group) -> Binding<Bool> {
        Binding(
            get: { group.isOpen },
            set: { open in
                if open { expanded.insert(group.id) } else { expanded.remove(group.id) }
            }
        )
    }

    /// All of the app's names, open or not, searched for or not.
    private func copy(_ app: UUID) {
        let rows = engine.domainHistory.apps[app]?.rows() ?? []
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RouteTexts.copiedDomains(rows), forType: .string)
    }
}

/// One name: where it came from, how often, when last, and whether it ever went around the VPN.
private struct DomainRow<Accessory: View>: View {
    let row: AppDomains.Row
    let now: Date
    /// Went around the VPN, but all of that is allowed now: shown, not as a warning.
    let allowed: Bool
    @ViewBuilder let accessory: Accessory

    var body: some View {
        let record = row.record
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: RouteTexts.domainName(row.domain, record))
                    .font(.callout.monospaced())
                    .foregroundStyle(record.isHint ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Text(verbatim: details(record))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let processes = RouteTexts.domainProcesses(row.processes) {
                    Text(verbatim: processes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .help(processes)
                }
            }
            Spacer(minLength: 4)
            if record.local {
                Badge(text: RouteTexts.localMark, color: .secondary, symbol: "house.fill")
                    .help(RouteTexts.localExplanation)
            }
            if record.wentAround, allowed {
                Badge(text: RouteTexts.wentAroundAllowedMark, color: .secondary, symbol: "checkmark.shield.fill")
                    .help(RouteTexts.wentAroundAllowedHelp)
            } else if record.wentAround {
                Badge(text: RouteTexts.wentAroundMark, color: Palette.warning, symbol: "exclamationmark.triangle.fill")
            }
            accessory
        }
    }

    /// `SNI · DNS · через en0 · 3 соединения · последний раз 5 мин назад`
    private func details(_ record: DomainRecord) -> String {
        let sources = RouteTexts.domainSources(record)
        return [
            sources.isEmpty ? nil : sources, RouteTexts.domainInterfaces(record),
            RouteTexts.connections(record.connections), RouteTexts.lastSeen(record.lastSeen, now: now),
        ]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}

/// «Правило» next to a domain: the user's own action for one of the processes that connected to it,
/// if such a connection goes around the VPN. Shows what is set once something is.
private struct ProcessRuleButton: View {
    let domain: String
    let destination: RouteAllowEntry
    let processes: [String]
    let rules: [ProcessRouteRule]
    let set: (String, RouteLeakAction?) -> Void

    var body: some View {
        let current = rules.filter { $0.destination == destination && processes.contains($0.process) }
        Menu {
            if processes.count == 1, let only = processes.first {
                choices(for: only, title: "\(only) → \(domain). \(RouteTexts.domainRuleMenuTitle)")
            } else {
                Text(RouteTexts.domainRuleMenuTitle)
                ForEach(processes, id: \.self) { process in
                    Menu(label(for: process)) { choices(for: process, title: "\(process) → \(domain)") }
                }
            }
        } label: {
            Label(RouteTexts.domainRuleLabel(current), systemImage: current.isEmpty ? "slider.horizontal.3" : "checkmark.shield.fill")
                .font(.caption)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .tint(current.isEmpty ? nil : .teal)
        .fixedSize()
        .help(RouteTexts.domainRuleHelp(domain: domain))
    }

    private func rule(for process: String) -> ProcessRouteRule? {
        rules.first { $0.process == process && $0.destination == destination }
    }

    private func label(for process: String) -> String {
        rule(for: process).map { "\(process) — \(RouteTexts.ruleAction($0.action).lowercased())" } ?? process
    }

    @ViewBuilder
    private func choices(for process: String, title: String) -> some View {
        Picker(title, selection: Binding(get: { rule(for: process)?.action }, set: { set(process, $0) })) {
            Text(RouteTexts.commonRuleChoice).tag(RouteLeakAction?.none)
            Divider()
            ForEach(RouteLeakAction.allCases, id: \.self) { action in
                Text(RouteTexts.ruleAction(action)).tag(Optional(action))
            }
        }
        .pickerStyle(.inline)
    }
}
