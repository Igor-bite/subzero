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
        /// Latest first, only those matching the search.
        let rows: [AppDomains.Row]
    }

    /// Groups with at least one row matching `query` (all rows when it is blank).
    static func groups(_ history: DomainHistory, rules: [AppRule], query: String) -> [Group] {
        let current = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let order = Dictionary(rules.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return history.apps
            .compactMap { id, app -> (Int, Group)? in
                let rows = app.rows(matching: query)
                guard !rows.isEmpty else { return nil }
                let rule = current[id]
                let name = rule?.name ?? app.name
                let title = RouteTexts.domainGroupTitle(name, count: app.domains.count, removed: rule == nil)
                return (order[id] ?? Int.max, Group(id: id, name: name, title: title, rows: rows))
            }
            .sorted { ($0.0, $0.1.name, $0.1.id.uuidString) < ($1.0, $1.1.name, $1.1.id.uuidString) }
            .map(\.1)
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
        let groups = DomainHistoryList.groups(history, rules: engine.config.apps, query: query)
        Section {
            if let caption = RouteTexts.domainsCaption(filter: engine.filterState, monitor: engine.config.routeMonitor) {
                Text(caption).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if history.apps.values.allSatisfy(\.domains.isEmpty) {
                Text(RouteTexts.domainsEmpty).foregroundStyle(.secondary)
            } else {
                TextField("Поиск", text: $query, prompt: Text("Поиск по доменам"))
                if groups.isEmpty {
                    Text(RouteTexts.domainsNoMatch).foregroundStyle(.secondary)
                }
                // Relative times move on even when nothing new comes in.
                TimelineView(.everyMinute) { context in
                    ForEach(groups) { group in
                        DisclosureGroup(isExpanded: expansion(of: group.id)) {
                            ForEach(group.rows, id: \.domain) { row in
                                DomainRow(row: row, now: context.date)
                            }
                            HStack {
                                Spacer()
                                Button("Скопировать") { copy(group.rows) }
                                Button("Очистить…", role: .destructive) { clearing = group }
                            }
                        } label: {
                            Text(group.title)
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
            Text("История хранится, пока вы её не очистите. Соединение считается один раз, сколько бы его ни было видно, пока оно не пропадёт дольше чем на 10 минут.")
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
    private func expansion(of id: UUID) -> Binding<Bool> {
        Binding(
            get: { !query.trimmingCharacters(in: .whitespaces).isEmpty || expanded.contains(id) },
            set: { open in
                if open { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }

    private func copy(_ rows: [AppDomains.Row]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(RouteTexts.copiedDomains(rows), forType: .string)
    }
}

/// One name: where it came from, how often, when last, and whether it ever went around the VPN.
private struct DomainRow: View {
    let row: AppDomains.Row
    let now: Date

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
            }
            Spacer(minLength: 4)
            if record.local {
                Badge(text: RouteTexts.localMark, color: .secondary, symbol: "house.fill")
            }
            if record.wentAround {
                Badge(text: RouteTexts.wentAroundMark, color: Palette.warning, symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    /// `SNI · DNS · 3 соединения · последний раз 5 мин назад`
    private func details(_ record: DomainRecord) -> String {
        let sources = RouteTexts.domainSources(record)
        return [sources.isEmpty ? nil : sources, RouteTexts.connections(record.connections), RouteTexts.lastSeen(record.lastSeen, now: now)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }
}
