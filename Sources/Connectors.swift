import SwiftUI
import AppKit

/// a server that gives the agent more tools over the Model Context Protocol: an issue tracker, docs, a browser
struct Connector: Identifiable, Equatable {
    enum Status: Equatable {
        case connected, pending, disabled, failed(String), needsAuth
        var isFailed: Bool { if case .failed = self { true } else { false } }
        var word: String {
            switch self { case .connected: "Connected"; case .pending: "Connecting"; case .disabled: "Off"; case .failed: "Failed"; case .needsAuth: "Needs sign-in" }
        }
        var color: Color {
            switch self { case .connected: Theme.green; case .pending: Theme.amber; case .disabled: Theme.dim; case .failed: Theme.red; case .needsAuth: Theme.amber }
        }
    }
    let name: String
    var status: Status
    var integrationID: String?
    /// where a remote one lives, or the command a local one starts with
    var url: String?
    var command: [String]?
    var id: String { name }
    var detail: String { url ?? command?.joined(separator: " ") ?? "" }
    var isLocal: Bool { command != nil }
    var offer: Offer? { Offer.all.first { $0.id == name } }
    var title: String { offer?.title ?? name }
}

/// connectors worth one click: each address answered a protocol handshake when this list was written
struct Offer: Identifiable {
    let id: String
    let title: String
    let blurb: String
    let icon: String
    let config: [String: Any]
    /// signs in through the browser the first time
    var auth = false

    static func remote(_ id: String, _ title: String, _ blurb: String, _ icon: String, _ url: String, auth: Bool = false) -> Offer {
        Offer(id: id, title: title, blurb: blurb, icon: icon, config: ["type": "remote", "url": url], auth: auth)
    }
    static let all: [Offer] = [
        .remote("context7", "Context7", "Current docs and examples for the libraries in your code", "books.vertical", "https://mcp.context7.com/mcp"),
        .remote("solana", "Solana", "Solana and Anchor docs, answered from the source", "bolt.horizontal", "https://mcp.solana.com/mcp"),
        .remote("deepwiki", "DeepWiki", "Ask questions about any public GitHub repository", "text.book.closed", "https://mcp.deepwiki.com/mcp"),
        Offer(id: "playwright", title: "Playwright", blurb: "Drive a real browser: click, type, read the page", icon: "cursorarrow.click.2", config: ["type": "local", "command": ["npx", "-y", "@playwright/mcp@latest"]]),
        .remote("linear", "Linear", "Read and update issues, projects and cycles", "list.bullet.rectangle", "https://mcp.linear.app/mcp", auth: true),
        .remote("sentry", "Sentry", "Look up errors, traces and releases", "exclamationmark.triangle", "https://mcp.sentry.dev/mcp", auth: true),
        .remote("notion", "Notion", "Search and edit pages and databases", "doc.plaintext", "https://mcp.notion.com/mcp", auth: true),
        .remote("supabase", "Supabase", "Tables, migrations, logs and branches", "cylinder.split.1x2", "https://mcp.supabase.com/mcp", auth: true),
        .remote("vercel", "Vercel", "Deployments, logs and project settings", "triangle", "https://mcp.vercel.com", auth: true),
        .remote("stripe", "Stripe", "Customers, payments and the API reference", "creditcard", "https://mcp.stripe.com", auth: true),
        .remote("figma", "Figma", "Read frames, variables and components from a design", "paintbrush.pointed", "https://mcp.figma.com/mcp", auth: true),
        .remote("cloudflare-docs", "Cloudflare Docs", "Workers, R2, D1 and the rest of the platform", "cloud", "https://docs.mcp.cloudflare.com/mcp"),
        .remote("huggingface", "Hugging Face", "Models, datasets, papers and Spaces", "face.smiling", "https://huggingface.co/mcp"),
    ]
}

extension Store {
    func loadConnectors() async {
        guard engine.state == .ready else { return }
        let list = (try? await engine.data("/api/mcp", query: here()) as? [[String: Any]]) ?? []
        let saved = ((await readConfig()["mcp"] as? [String: Any])?["servers"] as? [String: Any]) ?? [:]
        var out: [Connector] = list.compactMap { d in
            guard let name = d["name"] as? String else { return nil }
            let st = d["status"] as? [String: Any]
            let status: Connector.Status
            switch st?["status"] as? String {
            case "connected": status = .connected
            case "disabled": status = .disabled
            case "needs_auth": status = .needsAuth
            case "failed": status = .failed(st?["error"] as? String ?? "It did not start.")
            default: status = .pending
            }
            let conf = saved[name] as? [String: Any]
            return Connector(name: name, status: status, integrationID: d["integrationID"] as? String, url: conf?["url"] as? String, command: conf?["command"] as? [String])
        }
        // one just written to the file shows up before the engine has read it
        for (name, v) in saved where !out.contains(where: { $0.name == name }) {
            let conf = v as? [String: Any]
            out.append(Connector(name: name, status: (conf?["disabled"] as? Bool) == true ? .disabled : .pending, integrationID: nil, url: conf?["url"] as? String, command: conf?["command"] as? [String]))
        }
        connectors = out.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// keep asking until nothing is still connecting, so a new connector settles into its real state on screen
    func settleConnectors() async {
        for _ in 0..<24 {
            try? await Task.sleep(nanoseconds: 700_000_000)
            await loadConnectors()
            if !connectors.contains(where: { $0.status == .pending }) { return }
        }
    }

    func addConnector(_ name: String, config: [String: Any]) async {
        let ok = await editConfig { c in
            var mcp = c["mcp"] as? [String: Any] ?? [:]
            var servers = mcp["servers"] as? [String: Any] ?? [:]
            servers[name] = config
            mcp["servers"] = servers
            c["mcp"] = mcp
        }
        guard ok else { return }
        await loadConnectors()
        await settleConnectors()
        if let c = connectors.first(where: { $0.name == name }), c.status == .needsAuth { authorize(c) }
    }

    func removeConnector(_ c: Connector) async {
        await editConfig { conf in
            guard var mcp = conf["mcp"] as? [String: Any], var servers = mcp["servers"] as? [String: Any] else { return }
            servers[c.name] = nil
            mcp["servers"] = servers.isEmpty ? nil : servers
            conf["mcp"] = mcp.isEmpty ? nil : mcp
        }
        connectors.removeAll { $0.name == c.name }
        await settleConnectors()
    }

    func setConnector(_ c: Connector, on: Bool) async {
        await editConfig { conf in
            guard var mcp = conf["mcp"] as? [String: Any], var servers = mcp["servers"] as? [String: Any], var s = servers[c.name] as? [String: Any] else { return }
            s["disabled"] = on ? nil : true
            servers[c.name] = s; mcp["servers"] = servers; conf["mcp"] = mcp
        }
        if let i = connectors.firstIndex(where: { $0.name == c.name }) { connectors[i].status = on ? .pending : .disabled }
        await settleConnectors()
    }

    /// sign in to a connector: the engine hands out the address, the browser does the rest, the app waits for the answer
    func authorize(_ c: Connector) {
        guard let iid = c.integrationID, authorizing == nil else { return }
        authorizing = c.name
        authRun += 1
        let run = authRun
        Task {
            defer { if authRun == run { authorizing = nil } }
            do {
                let info = try await engine.data("/api/integration/\(iid)", query: here()) as? [String: Any]
                let methods = info?["methods"] as? [[String: Any]] ?? []
                let method = (methods.first { $0["type"] as? String == "oauth" } ?? methods.first)?["id"] as? String ?? iid
                guard let a = try await engine.data("/api/integration/\(iid)/connect/oauth", method: "POST", query: here(), json: ["methodID": method]) as? [String: Any],
                      let attempt = a["attemptID"] as? String, let s = a["url"] as? String, let url = URL(string: s) else { toast("\(c.title) did not offer a sign-in."); return }
                NSWorkspace.shared.open(url)
                for _ in 0..<240 {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                    guard authorizing == c.name, authRun == run else { _ = try? await engine.call("/api/integration/\(iid)/connect/oauth/\(attempt)", method: "DELETE", query: here()); return }
                    let st = try await engine.data("/api/integration/\(iid)/connect/oauth/\(attempt)", query: here()) as? [String: Any]
                    let status = st?["status"] as? String ?? "pending"
                    if status == "pending" { continue }
                    if status != "complete" { toast(Store.errorText(st?["error"]).nilIfEmpty ?? "The sign-in to \(c.title) did not finish.") }
                    break
                }
                guard authRun == run else { return }
                NSApp.activate(ignoringOtherApps: true)
                // the engine reconnects with the new sign-in; give it a nudge if it has not done so by itself
                await loadConnectors()
                if connectors.first(where: { $0.name == c.name })?.status == .needsAuth { _ = try? await engine.call("/api/experimental/mcp/\(c.name)/connect", method: "POST", query: here()) }
                await settleConnectors()
                if connectors.first(where: { $0.name == c.name })?.status == .connected { toast("\(c.title) connected") }
            } catch { toast(error.localizedDescription) }
        }
    }
    func cancelAuthorize() { authorizing = nil; authRun += 1 }
}

// MARK: the connectors page

struct ConnectorsPage: View {
    @EnvironmentObject var store: Store
    @State private var adding = false
    var body: some View {
        let mine = store.connectors
        let offers = Offer.all.filter { o in !mine.contains { $0.name == o.id } }
        VStack(alignment: .leading, spacing: 0) {
            PageHead(title: "Connectors", text: "Servers that hand the agent more tools: your tracker, your docs, a browser. They speak the Model Context Protocol and work in every folder.") {
                Button { adding = true } label: { Label("Add your own", systemImage: "plus") }.buttonStyle(Secondary())
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !mine.isEmpty {
                        Panel(title: "Yours") {
                            ForEach(mine) { c in ConnectorRow(connector: c); if c.id != mine.last?.id { Hair() } }
                        }
                    }
                    if !offers.isEmpty {
                        Panel(title: mine.isEmpty ? "Start with one of these" : "Add another") {
                            ForEach(offers) { o in OfferRow(offer: o); if o.id != offers.last?.id { Hair() } }
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
        }
        .card(isPresented: $adding) { ConnectorForm() }
        .task { await store.loadConnectors() }
    }
}

struct ConnectorRow: View {
    @EnvironmentObject var store: Store
    var connector: Connector
    @State private var hover = false
    var body: some View {
        let c = connector
        HStack(spacing: 12) {
            Glyph(icon: c.offer?.icon ?? (c.isLocal ? "terminal" : "point.3.connected.trianglepath.dotted"))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(c.title).font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink)
                    HStack(spacing: 5) {
                        if c.status == .pending || store.authorizing == c.name { ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 8, height: 8) }
                        else { Circle().fill(c.status.color).frame(width: 6, height: 6) }
                        Text(store.authorizing == c.name ? "Waiting for the browser" : c.status.word).font(Theme.sans(11.5)).foregroundStyle(Theme.mute)
                    }
                }
                if case .failed(let why) = c.status { Text(why).font(Theme.sans(11.5)).foregroundStyle(Theme.red).lineLimit(2) }
                else { Text(c.detail).font(Theme.mono(11)).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            if store.authorizing == c.name { Button("Cancel") { store.cancelAuthorize() }.buttonStyle(Secondary()) }
            else if c.status == .needsAuth { Button("Sign in") { store.authorize(c) }.buttonStyle(Primary()) }
            Toggle("", isOn: Binding(get: { c.status != .disabled }, set: { on in Task { await store.setConnector(c, on: on) } }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden().help(c.status == .disabled ? "Turn on" : "Turn off")
            Menu {
                if c.status == .needsAuth || c.status == .connected, c.integrationID != nil, !c.isLocal { Button("Sign in again") { store.authorize(c) } }
                Button("Copy address") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c.detail, forType: .string) }
                Divider()
                Button("Remove", role: .destructive) { Task { await store.removeConnector(c) } }
            } label: { Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Theme.mute).frame(width: 24, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

struct OfferRow: View {
    @EnvironmentObject var store: Store
    var offer: Offer
    @State private var busy = false
    var body: some View {
        HStack(spacing: 12) {
            Glyph(icon: offer.icon)
            VStack(alignment: .leading, spacing: 3) {
                Text(offer.title).font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink)
                Text(offer.blurb).font(Theme.sans(12)).foregroundStyle(Theme.mute).lineLimit(1)
            }
            Spacer(minLength: 8)
            if offer.auth { Text("sign-in").font(Theme.sans(11)).foregroundStyle(Theme.dim) }
            Button { busy = true; Task { await store.addConnector(offer.id, config: offer.config); busy = false } } label: {
                if busy { ProgressView().controlSize(.mini).frame(width: 30) } else { Text("Add") }
            }
            .buttonStyle(Secondary()).disabled(busy)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }
}

/// a connector that is not on the list: a web address, or a command that starts one on this Mac
struct ConnectorForm: View {
    @EnvironmentObject var store: Store
    @Environment(\.close) var dismiss
    @State private var local = false
    @State private var name = ""
    @State private var url = ""
    @State private var command = ""
    @State private var header = ""
    @State private var secret = ""
    var slug: String { name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }.reduce(into: "") { if !($1 == "-" && $0.hasSuffix("-")) { $0.append($1) } }.trimmingCharacters(in: CharacterSet(charactersIn: "-")) }
    var problem: String? {
        if slug.isEmpty { return nil }
        if store.connectors.contains(where: { $0.name == slug }) { return "There is already a connector called \(slug)." }
        if !local, !url.isEmpty, !(url.hasPrefix("https://") || url.hasPrefix("http://localhost") || url.hasPrefix("http://127.0.0.1")) { return "The address starts with https://" }
        return nil
    }
    var ready: Bool { !slug.isEmpty && problem == nil && (local ? !command.trimmingCharacters(in: .whitespaces).isEmpty : URL(string: url)?.host != nil) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add a connector").font(Theme.sans(15, .medium)).foregroundStyle(Theme.ink)
            Picker("", selection: $local) { Text("Web address").tag(false); Text("Command on this Mac").tag(true) }.pickerStyle(.segmented).labelsHidden()
            Field(title: "Name", text: $name, hint: "github")
            if local {
                Field(title: "Command", text: $command, hint: "npx -y @modelcontextprotocol/server-filesystem ~/Documents", mono: true)
                Text("The command runs on this Mac with your account's rights each time the app starts. Only add one you trust.").font(Theme.sans(11.5)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            } else {
                Field(title: "Address", text: $url, hint: "https://mcp.example.com/mcp", mono: true)
                HStack(alignment: .bottom, spacing: 8) {
                    Field(title: "Header (optional)", text: $header, hint: "Authorization", mono: true).frame(width: 170)
                    Field(title: "Value", text: $secret, hint: "Bearer …", mono: true, secure: true)
                }
                Text("Most servers sign in through the browser and need no header. A header you add is kept in the engine's settings file on this Mac.").font(Theme.sans(11.5)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { Text(problem).font(Theme.sans(12)).foregroundStyle(Theme.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                Button("Add") { add() }.buttonStyle(Primary()).keyboardShortcut(.defaultAction).disabled(!ready).opacity(ready ? 1 : 0.45)
            }
        }
        .padding(22).frame(width: 480)
        .background(Theme.raised)
    }
    func add() {
        var config: [String: Any]
        if local { config = ["type": "local", "command": Self.words(command)] }
        else {
            config = ["type": "remote", "url": url.trimmingCharacters(in: .whitespaces)]
            let h = header.trimmingCharacters(in: .whitespaces), v = secret.trimmingCharacters(in: .whitespaces)
            if !h.isEmpty, !v.isEmpty { config["headers"] = [h: v] }
        }
        let n = slug
        dismiss()
        Task { await store.addConnector(n, config: config) }
    }
    /// split a command line the way a shell would for the simple cases: spaces, with quotes kept together
    static func words(_ line: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character? = nil
        for ch in line.trimmingCharacters(in: .whitespaces) {
            if let q = quote { if ch == q { quote = nil } else { cur.append(ch) } }
            else if ch == "\"" || ch == "'" { quote = ch }
            else if ch == " " { if !cur.isEmpty { out.append(cur); cur = "" } }
            else { cur.append(ch) }
        }
        if !cur.isEmpty { out.append(cur) }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return out.map { $0 == "~" ? home : $0.hasPrefix("~/") ? home + $0.dropFirst(1) : $0 }
    }
}
