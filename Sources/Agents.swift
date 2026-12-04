import SwiftUI
import AppKit

/// an agent the engine knows: the ones that hold the conversation, and the subagents they hand work to
struct AgentInfo: Identifiable, Equatable {
    let id: String
    var name: String
    var about: String
    var system: String
    /// "primary" holds the conversation, "subagent" is handed a task, "all" does either
    var mode: String
    var model: String?
    /// made in this app and kept in the engine's settings, so it can be changed or removed
    var custom: Bool
    var readOnly: Bool
    var isSubagent: Bool { mode != "primary" }
    var icon: String {
        switch id { case "explore": "binoculars"; case "general": "person.2"; case "build": "hammer"; case "plan": "list.bullet.clipboard"; default: readOnly ? "eye" : "person.crop.square" }
    }
}

extension Store {
    func loadAgents() async {
        guard engine.state == .ready else { return }
        let list = (try? await engine.data("/api/agent", query: here()) as? [[String: Any]]) ?? []
        let saved = await readConfig()["agents"] as? [String: Any] ?? [:]
        agents = list.compactMap { d in
            guard let id = d["id"] as? String, (d["hidden"] as? Bool) != true else { return nil }
            let conf = saved[id] as? [String: Any]
            let rules = (conf?["permissions"] as? [[String: Any]]) ?? []
            let model: String? = (d["model"] as? [String: Any]).flatMap { m in (m["providerID"] as? String).flatMap { p in ((m["id"] ?? m["model"]) as? String).map { p + "/" + $0 } } }
            return AgentInfo(id: id, name: d["name"] as? String ?? id, about: d["description"] as? String ?? "", system: (conf?["system"] ?? d["system"]) as? String ?? "",
                             mode: d["mode"] as? String ?? "subagent", model: (conf?["model"] as? String) ?? (conf == nil ? nil : model), custom: conf != nil,
                             readOnly: rules.contains { $0["action"] as? String == "edit" && $0["effect"] as? String == "deny" })
        }
    }
    var subagents: [AgentInfo] { agents.filter(\.isSubagent) }

    /// write a subagent into the engine's settings; the engine offers it to the main agent from the next turn on
    func saveAgent(id: String, about: String, system: String, model: String?, readOnly: Bool) async -> Bool {
        var a: [String: Any] = ["description": about, "system": system, "mode": "subagent"]
        if let model { a["model"] = model }
        if readOnly { a["permissions"] = ["edit", "write", "patch"].map { ["action": $0, "resource": "*", "effect": "deny"] } }
        let ok = await editConfig { c in
            var all = c["agents"] as? [String: Any] ?? [:]
            all[id] = a
            c["agents"] = all
        }
        guard ok else { return false }
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 300_000_000)
            await loadAgents()
            if agents.contains(where: { $0.id == id && $0.about == about }) { break }
        }
        return true
    }

    func deleteAgent(_ a: AgentInfo) async {
        await editConfig { c in
            guard var all = c["agents"] as? [String: Any] else { return }
            all[a.id] = nil
            c["agents"] = all.isEmpty ? nil : all
        }
        agents.removeAll { $0.id == a.id }
        try? await Task.sleep(nanoseconds: 600_000_000)
        await loadAgents()
    }

    /// open the session a subagent worked in, with the way back in the header
    func openChild(_ id: String) {
        Task {
            if !sessions.contains(where: { $0.id == id }), let d = try? await engine.data("/api/session/\(id)") as? [String: Any], let row = Store.row(d) { sessions.append(row) }
            guard sessions.contains(where: { $0.id == id }) else { toast("That session is gone."); return }
            current = id
            draftProject = nil
            await loadMessages(id)
        }
    }

    /// what a subagent handed back, without the wrapper the engine puts around it
    nonisolated static func report(_ output: String) -> String {
        output.replacingOccurrences(of: #"^\s*<subagent[^>]*>\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*</subagent>\s*$"#, with: "", options: .regularExpression)
    }
}

// MARK: the agents page

struct AgentsPage: View {
    @EnvironmentObject var store: Store
    @State private var editing: AgentDraft?
    var body: some View {
        let mine = store.agents.filter(\.custom)
        let builtin = store.agents.filter { !$0.custom }
        VStack(alignment: .leading, spacing: 0) {
            PageHead(title: "Agents", text: "The main agent hands side work to subagents: each runs in its own context and reports back, so a long search does not crowd the conversation. Name one with @ to ask for it.") {
                Button { editing = AgentDraft() } label: { Label("New subagent", systemImage: "plus") }.buttonStyle(Secondary())
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !mine.isEmpty {
                        Panel(title: "Yours") {
                            ForEach(mine) { a in AgentRow(agent: a) { editing = AgentDraft(a) }; if a.id != mine.last?.id { Hair() } }
                        }
                    }
                    Panel(title: "Built in") {
                        ForEach(builtin) { a in AgentRow(agent: a, edit: nil); if a.id != builtin.last?.id { Hair() } }
                    }
                    if mine.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Ideas for your own").font(Theme.sans(11, .medium)).foregroundStyle(Theme.dim)
                            HStack(spacing: 8) {
                                ForEach(AgentDraft.ideas, id: \.id) { d in
                                    Button { editing = d } label: {
                                        Text(d.id).font(Theme.sans(12)).foregroundStyle(Theme.ink2).padding(.horizontal, 11).frame(height: 28)
                                            .background(Capsule().fill(Color.white.opacity(0.04))).overlay(Capsule().strokeBorder(Theme.line))
                                    }.buttonStyle(Quiet())
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
        .card(item: $editing) { d in AgentForm(draft: d) }
        .task { await store.loadAgents() }
    }
}

struct AgentRow: View {
    @EnvironmentObject var store: Store
    var agent: AgentInfo
    var edit: (() -> Void)?
    var body: some View {
        HStack(spacing: 12) {
            Glyph(icon: agent.icon)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(agent.isSubagent ? "@" + agent.id : agent.name).font(agent.isSubagent ? Theme.mono(12.5, .medium) : Theme.sans(13, .medium)).foregroundStyle(Theme.ink)
                    if !agent.isSubagent { Chip(text: "main") }
                    if agent.readOnly { Chip(text: "read only") }
                }
                Text(agent.about.isEmpty ? "No description" : agent.about).font(Theme.sans(12)).foregroundStyle(Theme.mute).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let edit {
                Button("Edit", action: edit).buttonStyle(Secondary())
                Menu {
                    Button("Remove", role: .destructive) { Task { await store.deleteAgent(agent) } }
                } label: { Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Theme.mute).frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

struct AgentDraft: Identifiable {
    var id = ""
    var about = ""
    var system = ""
    var model: String?
    var readOnly = false
    var existing = false
    init() {}
    init(id: String, about: String, system: String, readOnly: Bool) { self.id = id; self.about = about; self.system = system; self.readOnly = readOnly }
    init(_ a: AgentInfo) { id = a.id; about = a.about; system = a.system; model = a.model; readOnly = a.readOnly; existing = true }
    static let ideas: [AgentDraft] = [
        AgentDraft(id: "reviewer", about: "Reviews the current changes for real bugs. Use after a round of edits, before saying the work is done.",
                   system: "You review code changes. Read the diff and the code around it, then report only problems that would cause wrong behaviour: logic errors, missed cases, broken callers, unsafe handling of input. For each one give the file, the line and a one-sentence reason. Say plainly when you found nothing. Do not comment on style.", readOnly: true),
        AgentDraft(id: "tester", about: "Writes and runs tests for a function or module, and reports what failed. Use when a change needs coverage.",
                   system: "You write tests in the project's own test framework and conventions. Read the code under test and existing tests first. Cover the normal path, the edges and the failure cases, run the tests, and report what passed and what failed with the output.", readOnly: false),
        AgentDraft(id: "auditor", about: "Audits a Solana program or EVM contract for security problems. Use before a deploy or when touching account checks.",
                   system: "You audit smart contracts. For Solana programs check signer and owner checks, account validation, PDA seeds and bumps, arithmetic, reinitialisation and CPI targets. For EVM contracts check access control, reentrancy, unchecked calls, arithmetic and upgrade paths. Report each finding with the file, the line, why it is exploitable and the smallest fix. Separate confirmed problems from things worth a second look.", readOnly: true),
    ]
}

struct AgentForm: View {
    @EnvironmentObject var store: Store
    @Environment(\.close) var dismiss
    @State var draft: AgentDraft
    @State private var saving = false
    var slug: String { draft.id.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce(into: "") { if !($1 == "-" && $0.hasSuffix("-")) { $0.append($1) } }.trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
    var problem: String? {
        if !draft.existing, store.agents.contains(where: { $0.id == slug }) { return "There is already an agent called \(slug)." }
        return nil
    }
    var ready: Bool { !slug.isEmpty && problem == nil && !draft.about.trimmingCharacters(in: .whitespaces).isEmpty && !draft.system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(draft.existing ? "Edit @\(draft.id)" : "New subagent").font(Theme.sans(15, .medium)).foregroundStyle(Theme.ink)
            if !draft.existing { Field(title: "Name", text: $draft.id, hint: "reviewer", mono: true) }
            VStack(alignment: .leading, spacing: 5) {
                Field(title: "When to use it", text: $draft.about, hint: "Reviews the current changes for real bugs. Use after a round of edits.")
                Text("The main agent reads this line to decide when to hand work over.").font(Theme.sans(11.5)).foregroundStyle(Theme.dim)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Instructions").font(Theme.sans(11.5, .medium)).foregroundStyle(Theme.mute)
                TextEditor(text: $draft.system).font(Theme.sans(12.5)).foregroundStyle(Theme.ink).scrollContentBackground(.hidden)
                    .padding(8).frame(height: 150)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.well))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.line))
            }
            HStack(spacing: 14) {
                Menu {
                    Button { draft.model = nil } label: { if draft.model == nil { Label("Same as the session", systemImage: "checkmark") } else { Text("Same as the session") } }
                    Divider()
                    ForEach(store.models.filter { !$0.locked }) { m in
                        Button { draft.model = m.key } label: { if draft.model == m.key { Label(m.name, systemImage: "checkmark") } else { Text(m.name) } }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cpu").font(.system(size: 10.5))
                        Text(store.models.first { $0.key == draft.model }?.name ?? "Same model as the session")
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
                    }.font(Theme.sans(12)).foregroundStyle(Theme.ink2)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                Toggle(isOn: $draft.readOnly) { Text("Read only: it may not edit files").font(Theme.sans(12)).foregroundStyle(Theme.ink2) }.toggleStyle(.checkbox)
                Spacer()
            }
            if let problem { Text(problem).font(Theme.sans(12)).foregroundStyle(Theme.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") {
                    saving = true
                    Task { if await store.saveAgent(id: slug, about: draft.about.trimmingCharacters(in: .whitespaces), system: draft.system.trimmingCharacters(in: .whitespacesAndNewlines), model: draft.model, readOnly: draft.readOnly) { dismiss() }; saving = false }
                }.buttonStyle(Primary()).disabled(!ready || saving).opacity(ready ? 1 : 0.45)
            }
        }
        .padding(22).frame(width: 540)
        .background(Theme.raised)
    }
}
