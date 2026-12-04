import AgentKit
import SwiftUI

struct StoragePage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.edition) private var edition
    @State private var confirming: [StorageEntry]?

    var body: some View {
        let storage = model.storage
        let trashable = StorageSelection(storage.selectedEntries)
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "Storage", subtitle: subtitle(storage)) {
                if storage.isScanning || storage.isTrashing {
                    ProgressView()
                        .controlSize(.small)
                }
                Button { storage.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(storage.isScanning)
                    .tooltip("Measure the folders again")
                Button { ask(storage.selectedEntries) } label: { Image(systemName: "trash") }
                    .disabled(trashable.entries.isEmpty || storage.isTrashing)
                    .tooltip(trashable.entries.isEmpty ? "Select files or folders to move them to the Trash"
                                                       : "Move the selected items to the Trash")
            }
            if let notice = storage.notice {
                StorageNoticeCard(notice: notice) { storage.dismissNotice() }
            }
            HStack(alignment: .top, spacing: 12) {
                Card(prominent: true, padding: 0, clipsContent: true) {
                    StorageTable(ask: ask)
                }
                .frame(maxHeight: .infinity)
                VStack(spacing: 12) {
                    StorageSelectionCard(ask: ask)
                    if edition.needsFolderGrants { StorageAccessCard() }
                    Spacer(minLength: 0)
                }
                .frame(width: 270)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(24)
        .task(id: model.history.isDashboardVisible) { storage.setActive(model.history.isDashboardVisible) }
        .onDisappear { storage.setActive(false) }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirming != nil },
                                                               set: { if !$0 { confirming = nil } }),
                            titleVisibility: .visible, presenting: confirming) { entries in
            Button("Move to Trash", role: .destructive) { storage.moveToTrash(entries) }
            Button("Cancel", role: .cancel) {}
        } message: { entries in
            Text(StorageText.confirmMessage(entries))
        }
    }

    private var confirmTitle: String {
        guard let confirming else { return "" }
        let chosen = StorageSelection(confirming).entries
        return chosen.count == 1 ? "Move “\(model.storage.title(of: chosen[0]))” to the Trash?"
                                 : "Move \(chosen.count) items to the Trash?"
    }

    private func ask(_ entries: [StorageEntry]) {
        guard !StorageSelection(entries).entries.isEmpty else { return }
        confirming = entries
    }

    private func subtitle(_ storage: AgentStorage) -> String {
        guard storage.scanned else { return "What your agents keep on this Mac" }
        return "\(Format.bytes(storage.total)) that Claude Code, Copilot CLI and Codex CLI keep on this Mac"
    }
}

struct StorageTable: View {
    @Environment(AppModel.self) private var model
    let ask: ([StorageEntry]) -> Void

    var body: some View {
        let storage = model.storage
        let rows = storage.rows
        Table(rows, selection: Binding(get: { storage.selection }, set: { storage.selection = $0 })) {
            TableColumn("Name") { row in
                StorageNameCell(row: row)
            }
            .width(min: 200, ideal: 290)
            TableColumn("Size") { row in
                Text(row.size.map(Format.bytes) ?? "–")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 62, ideal: 70)
            TableColumn("Items") { row in
                Text(row.items.map(Format.count) ?? "–")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 48, ideal: 56)
            TableColumn("Last change") { row in
                StorageWhen(date: row.modified)
            }
            .width(min: 64, ideal: 74)
        }
        .tableStyle(.inset)
        .scrollContentBackground(.hidden)
        .font(.system(size: 12))
        .onKeyPress(keys: [.rightArrow, .leftArrow]) { press in
            let ids = storage.selection.filter { id in rows.contains { $0.id == id && $0.expandable } }
            guard !ids.isEmpty else { return .ignored }
            for id in ids {
                if press.key == .rightArrow { storage.expand(id) } else { storage.collapse(id) }
            }
            return .handled
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let entries = ids.compactMap(storage.entry)
            if ids.count == 1, let entry = entries.first, let key = entry.session, storage.labels[key] != nil {
                Button("Show in Sessions") { model.history.openSession(key) }
            }
            if !entries.isEmpty {
                Button("Move to Trash…") { ask(entries) }
                    .disabled(StorageSelection(entries).entries.isEmpty)
            }
        } primaryAction: { ids in
            if ids.count == 1, let id = ids.first, let entry = storage.entry(id), let key = entry.session,
               storage.labels[key] != nil {
                model.history.openSession(key)
            } else {
                for id in ids where rows.contains(where: { $0.id == id && $0.expandable }) { storage.toggle(id) }
            }
        }
    }
}

private struct StorageWhen: View {
    @Environment(\.clock) private var clock
    let date: Date?

    var body: some View {
        Text(date.map { Format.shortWhen($0, now: clock.now) } ?? "–")
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }
}

struct StorageNameCell: View {
    @Environment(AppModel.self) private var model
    @Environment(\.clock) private var clock
    let row: StorageRow

    var body: some View {
        let storage = model.storage
        HStack(spacing: 6) {
            Color.clear.frame(width: CGFloat(row.depth) * 16, height: 1)
            if row.expandable {
                let open = storage.expanded.contains(row.id)
                Button { storage.toggle(row.id) } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .tooltip(open ? "Collapse" : "Expand")
            } else {
                Color.clear.frame(width: 14, height: 1)
            }
            icon
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12.5, weight: row.depth == 0 ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isPlaceholder ? Color.secondary : Color.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            trailing
        }
        .padding(.vertical, 2)
    }

    private var isPlaceholder: Bool {
        switch row.kind {
        case .loading, .empty, .failed, .nothing: return true
        default: return false
        }
    }

    @ViewBuilder private var icon: some View {
        switch row.kind {
        case .agent(let source), .nothing(let source):
            SourceBadge(source: source, size: 20)
        case .area(let summary):
            Image(systemName: StorageText.symbol(summary.area.kind))
                .foregroundStyle(source(summary.area.agent))
                .frame(width: 18)
        case .entry(let entry):
            Image(systemName: StorageText.symbol(entry))
                .foregroundStyle(entry.level == .session ? Color.accentColor : Color.secondary)
                .frame(width: 18)
        case .loading:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 18)
        case .empty, .failed:
            Color.clear.frame(width: 18, height: 1)
        }
    }

    private func source(_ agent: AgentSource) -> Color {
        SourceBadge.color(for: agent)
    }

    private var title: String {
        switch row.kind {
        case .agent(let source), .nothing(let source): return source.displayName
        case .area(let summary): return summary.area.title
        case .entry(let entry): return model.storage.title(of: entry)
        case .loading: return "Measuring…"
        case .empty: return "Empty"
        case .failed(let reason): return "Couldn't read this folder: \(reason)"
        }
    }

    private var subtitle: String? {
        let storage = model.storage
        switch row.kind {
        case .agent: return nil
        case .nothing: return "Keeps nothing Hoply can show"
        case .area(let summary): return StorageText.areaDetail(summary)
        case .entry(let entry):
            if let label = storage.label(of: entry) {
                var parts: [String] = []
                if let last = label.lastAt { parts.append("Last active \(Format.lastActive(last, now: clock.now))") }
                if let cwd = label.cwd, entry.area != .claudeScratchpads, entry.area != .claudeProjects {
                    parts.append(Format.path(cwd))
                }
                if case .running? = entry.refusal { parts.append("running") }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }
            if let folder = storage.folder(ofProject: entry) { return Format.path(folder) }
            if entry.level == .session { return entry.session.map { "\($0.source.displayName) session" } }
            return nil
        case .loading, .empty, .failed: return nil
        }
    }

    @ViewBuilder private var trailing: some View {
        let storage = model.storage
        switch row.kind {
        case .area(let summary):
            if summary.area.id == .claudeScratchpads, summary.access.asksForGrant {
                Button(StorageText.allowTitle(summary.access)) {
                    storage.allowClaudeScratch()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Opens a window at \(Format.path(summary.area.root)). Pick that folder so Hoply can show and delete scratchpads.")
            } else if summary.access != .full, summary.access != .notFound,
                      summary.entry != nil || !summary.access.canRead {
                StorageAccessBadge(access: summary.access)
            } else if let refusal = summary.entry?.refusal, refusal == .agentProgram {
                Image(systemName: StorageText.refusalSymbol(refusal))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(refusal.message)
                    .accessibilityLabel(Text(refusal.message))
            }
        case .entry(let entry):
            if let key = entry.session, storage.labels[key] != nil {
                Button { model.history.openSession(key) } label: { Image(systemName: "arrow.forward.circle") }
                    .buttonStyle(.borderless)
                    .tooltip("Show this session on the Sessions page")
            }
            if let refusal = entry.refusal {
                Image(systemName: StorageText.refusalSymbol(refusal))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(refusal.message)
                    .accessibilityLabel(Text(refusal.message))
            }
        default:
            EmptyView()
        }
    }
}

struct StorageAccessBadge: View {
    let access: StorageAccess

    var body: some View {
        let (label, color) = style
        let reason: String? = if case .broken(let reason) = access { reason } else { nil }
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
            .help(reason ?? label)
    }

    private var style: (String, Color) {
        switch access {
        case .full: return ("Allowed", .green)
        case .readOnly: return ("Read-only", .orange)
        case .needsGrant: return ("Needs access", .orange)
        case .notFound: return ("No folder", .secondary)
        case .broken: return ("Access lost", .red)
        }
    }
}

struct StorageSelectionCard: View {
    @Environment(AppModel.self) private var model
    let ask: ([StorageEntry]) -> Void

    var body: some View {
        let storage = model.storage
        let selected = storage.selectedEntries
        let chosen = StorageSelection(selected)
        let refused = selected.filter { !$0.canTrash }
        Card(prominent: true, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(selected.isEmpty ? "Move to Trash" : "Selection")
                if selected.isEmpty {
                    Text("Select files or folders in the list, several with ⌘ or ⇧, to move them to the Trash. Double-click a session to open it on the Sessions page.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if chosen.entries.isEmpty {
                        Text(selected.count == 1 ? "This item can't go to the Trash."
                                                 : "None of these can go to the Trash.")
                            .font(.system(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Format.bytes(chosen.size))
                                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                            Text(StorageText.selectionCaption(chosen, selected: selected.count))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if chosen.warnsOnTrash {
                        Label(StorageText.historyWarning(sessions: chosen.sessions.count), systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if chosen.mayBelongToRunningSession {
                        Label(StorageText.runningWarning, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !refused.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(refused.prefix(4), id: \.id) { entry in
                                Label {
                                    Text("\(storage.title(of: entry)): \(entry.refusal?.message ?? "")")
                                        .fixedSize(horizontal: false, vertical: true)
                                } icon: {
                                    Image(systemName: entry.refusal.map(StorageText.refusalSymbol) ?? "lock.fill")
                                }
                            }
                            if refused.count > 4 {
                                Text("And \(refused.count - 4) more that stay.")
                            }
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }
                    Button(role: .destructive) { ask(selected) } label: {
                        Label("Move to Trash…", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .disabled(chosen.entries.isEmpty || storage.isTrashing)
                }
            }
        }
    }
}

struct StorageAccessCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let storage = model.storage
        Card(prominent: true, padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle("Folder access")
                ForEach(StorageText.grants(storage.summaries), id: \.area.id) { summary in
                    HStack(alignment: .top, spacing: 8) {
                        SourceBadge(source: summary.area.agent, size: 20)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(Format.path(summary.area.grantScope == .claudeScratch ? summary.area.root
                                                                                     : summary.area.agentRoot))
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            StorageAccessBadge(access: summary.access)
                            Text(StorageText.grantDetail(summary.access))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if summary.area.grantScope == .claudeScratch, summary.access.asksForGrant {
                                Button(StorageText.allowTitle(summary.access)) { model.storage.allowClaudeScratch() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                    .padding(.top, 2)
                            }
                        }
                    }
                }
                Hint("Folders for Claude Code, Copilot and Codex are allowed in Settings → Folder access. Claude Code's scratchpads sit outside your home folder and are allowed here.")
            }
        }
    }
}

struct StorageNoticeCard: View {
    let notice: AgentStorage.Notice
    let dismiss: () -> Void

    var body: some View {
        Card(prominent: true, tint: notice.isError ? .orange : .green, padding: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(notice.isError ? Color.orange : Color.green)
                Text(notice.text)
                    .font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .tooltip("Hide")
            }
        }
    }
}

enum StorageText {
    static func symbol(_ kind: StorageKind) -> String {
        switch kind {
        case .scratch: return "note.text"
        case .history: return "text.bubble"
        case .checkpoints: return "clock.arrow.circlepath"
        case .cache: return "shippingbox"
        case .logs: return "doc.plaintext"
        case .backups: return "externaldrive"
        case .program: return "gearshape.2"
        }
    }

    static func symbol(_ entry: StorageEntry) -> String {
        switch entry.level {
        case .session: return "bubble.left.and.text.bubble.right"
        case .project: return "folder"
        case .date: return "calendar"
        default: return entry.isDirectory ? "folder" : "doc"
        }
    }

    static func refusalSymbol(_ refusal: StorageRefusal) -> String {
        switch refusal {
        case .running: return "play.circle"
        case .readOnly, .noAccess: return "eye"
        default: return "lock.fill"
        }
    }

    static func areaDetail(_ summary: StorageAreaSummary) -> String {
        let path = Format.path(summary.area.root)
        switch summary.access {
        case .full, .readOnly:
            return summary.entry == nil ? "\(path) · not on this Mac" : path
        case .needsGrant: return path
        case .notFound:
            return summary.area.grantScope == .claudeScratch ? "\(path) · not there; macOS clears it on restart"
                                                             : "\(path) · not on this Mac"
        case .broken: return path
        }
    }

    static func grants(_ summaries: [StorageAreaSummary]) -> [StorageAreaSummary] {
        var order: [String] = []
        var grants: [String: StorageAreaSummary] = [:]
        for summary in summaries {
            let key = summary.area.grantScope == .claudeScratch ? "scratch" : summary.area.folder.rawValue
            guard let shown = grants[key] else {
                order.append(key)
                grants[key] = summary
                continue
            }
            if rank(summary.access) < rank(shown.access) { grants[key]?.access = summary.access }
        }
        return order.compactMap { grants[$0] }
    }

    // A missing area folder says nothing about the grant, so any other area's state wins over it.
    private static func rank(_ access: StorageAccess) -> Int {
        switch access {
        case .broken: return 0
        case .needsGrant: return 1
        case .readOnly: return 2
        case .full: return 3
        case .notFound: return 4
        }
    }

    static func grantDetail(_ access: StorageAccess) -> String {
        switch access {
        case .full: return "Hoply can show it and move what you pick to the Trash."
        case .readOnly: return "Read-only: the tree shows, but nothing can go to the Trash. Allow it again to delete."
        case .needsGrant: return "Not allowed yet, so its files don't show."
        case .notFound: return "Not on this Mac."
        case .broken(let reason): return "\(reason). Allow it again."
        }
    }

    static func selectionCaption(_ chosen: StorageSelection, selected: Int) -> String {
        let items = chosen.items == 1 ? "1 file" : "\(Format.count(chosen.items)) files"
        let rows = chosen.entries.count == 1 ? "1 item" : "\(chosen.entries.count) items"
        var caption = "\(rows) · \(items) can go to the Trash"
        let staying = selected - chosen.entries.count
        if staying > 0 { caption += " · \(staying) stay" }
        return caption
    }

    static let runningWarning = "Some of this may belong to a Claude Code session that is still running. Moving it to the Trash can break that session."

    static func historyWarning(sessions: Int) -> String {
        let which = sessions == 1 ? "this session" : "these sessions"
        return "Includes session history: resume and the iPhone conversation stop working for \(which). Hoply's spend history stays."
    }

    static func allowTitle(_ access: StorageAccess) -> String {
        switch access {
        case .readOnly: return "Allow Again…"
        case .broken: return "Choose Again…"
        default: return "Allow Access…"
        }
    }

    static func confirmMessage(_ entries: [StorageEntry]) -> String {
        let chosen = StorageSelection(entries)
        let files = chosen.items == 1 ? "1 file" : "\(Format.count(chosen.items)) files"
        var parts = ["\(Format.bytes(chosen.size)), \(files). You can put them back from the Trash until you empty it."]
        if chosen.warnsOnTrash { parts.append(historyWarning(sessions: chosen.sessions.count)) }
        if chosen.mayBelongToRunningSession { parts.append(runningWarning) }
        let staying = entries.count - chosen.entries.count
        if staying > 0 {
            parts.append(staying == 1 ? "1 selected item can't be moved and stays." : "\(staying) selected items can't be moved and stay.")
        }
        return parts.joined(separator: "\n\n")
    }
}
