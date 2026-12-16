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
    static func groups(_ history: DomainHistory, rules: [AppRule], query: String, expanded: Set<UUID>) -> [Group] {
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
                    id: id, name: name, title: title, wentAround: app.wentAround, isOpen: isOpen, rows: rows
                ))
            }
            .sorted { ($0.0, $0.1.name, $0.1.id.uuidString) < ($1.0, $1.1.name, $1.1.id.uuidString) }
            .map(\.1)
    }
    /// What the domain's button can bind to a process: the domain as an exact name, one entry per process
    /// that connected to it, by name. None for a reverse DNS name (it never allows anything) or an address.
    static func processOptions(_ row: AppDomains.Row) -> [ProcessRouteAllowEntry] {
        guard !row.record.isHint, let entry = RouteAllowEntry(parsing: row.domain), entry.kind == .domain else { return [] }
        return row.record.processes
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { ProcessRouteAllowEntry(process: $0, entry: entry) }
    }
}

/// «Домены программ»: names each protected app connected to, kept until the user clears them.
struct DomainHistorySection: View {
    let engine: GuardEngine
    @State private var query = ""
    @State private var expanded: Set<UUID> = []
    @State private var clearing: DomainHistoryList.Group?
    @State private var clearingAll = false

    var body: some View {
        let history = engine.domainHistory
        let groups = DomainHistoryList.groups(history, rules: engine.config.apps, query: query, expanded: expanded)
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
                    DisclosureGroup(isExpanded: expansion(of: group)) {
                        let rule = engine.config.apps.first { $0.id == group.id }
                        ForEach(group.rows, id: \.domain) { row in
                            // Relative times move on even when nothing new comes in.
                            TimelineView(.everyMinute) { context in
                                DomainRow(row: row, now: context.date) {
                                    // A removed rule has nothing to keep the entry in.
                                    if let rule {
                                        ProcessAllowButton(
                                            domain: row.domain, options: DomainHistoryList.processOptions(row),
                                            allowed: Set(rule.routeProcessAllowed)
                                        ) { entry, on in
                                            engine.setProcessDestination(entry, allowed: on, for: rule.id)
                                        }
                                    }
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
                    }
                }
                HStack {
                    Spacer()
                    Button("Очистить всю историю…", role: .destructive) { clearingAll = true }
                }
            }
        } header: {
            Label { Text(RouteTexts.domainsTitle) } icon: { IconTile(symbol: "globe", color: .blue) }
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
            if record.wentAround {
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

/// «+» next to a domain: lets one of the processes that connected to it go there around the VPN
/// (`glab: gitlab.com`). One process: a click toggles it; several: a menu of them.
private struct ProcessAllowButton: View {
    let domain: String
    let options: [ProcessRouteAllowEntry]
    let allowed: Set<ProcessRouteAllowEntry>
    let set: (ProcessRouteAllowEntry, Bool) -> Void

    var body: some View {
        if !options.isEmpty {
            let on = options.filter { allowed.contains($0) }
            let help = RouteTexts.processAllowHelp(
                domain: domain, processes: options.map(\.process), allowed: on.map(\.process))
            Group {
                if options.count == 1, let only = options.first {
                    Button { set(only, on.isEmpty) } label: { icon(on: !on.isEmpty) }
                        .buttonStyle(.plain)
                } else {
                    Menu {
                        Section(RouteTexts.processAllowMenuTitle) {
                            ForEach(options, id: \.self) { option in
                                Toggle(
                                    option.process,
                                    isOn: Binding(get: { allowed.contains(option) }, set: { set(option, $0) })
                                )
                            }
                        }
                    } label: {
                        icon(on: !on.isEmpty)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .help(help)
            .accessibilityLabel(help)
        }
    }

    private func icon(on: Bool) -> some View {
        Image(systemName: on ? "checkmark.shield.fill" : "plus.circle")
            .foregroundStyle(on ? Color.teal : Color.secondary)
    }
}
