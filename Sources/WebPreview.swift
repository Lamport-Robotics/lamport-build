import SwiftUI
import WebKit
import AppKit

struct ConsoleLine: Identifiable, Equatable {
    let id = UUID()
    let level: String
    let text: String
}

/// a dev server the preview started through the engine, with what it has printed so far
struct DevServer: Equatable {
    let id: String
    let command: String
    var log = ""
    var url: String?
    var running = true
}

/// one folder's preview: a web view that stays alive behind the other tabs, and what the page has logged
@MainActor
final class WebPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let root: String
    let web: WKWebView
    @Published var address: String
    @Published var url: URL?
    @Published var loading = false
    @Published var canBack = false
    @Published var canForward = false
    @Published var problem: String?
    @Published var console: [ConsoleLine] = []
    private var watch: [NSKeyValueObservation] = []

    /// console errors, uncaught exceptions and failed loads, passed up to the app as the page produces them
    static let tap = """
    (function(){
      var send=function(level,args){try{window.webkit.messageHandlers.desk.postMessage({level:level,text:Array.prototype.map.call(args,function(a){try{return typeof a==='string'?a:(a instanceof Error?(a.stack||a.message):JSON.stringify(a))}catch(e){return String(a)}}).join(' ').slice(0,2000)})}catch(e){}};
      ['error','warn'].forEach(function(l){var o=console[l];console[l]=function(){send(l,arguments);return o.apply(console,arguments)}});
      window.addEventListener('error',function(e){if(e.message){send('error',[e.message+(e.filename?' ('+e.filename.split('/').pop()+':'+e.lineno+')':'')])}else if(e.target&&(e.target.src||e.target.href)){send('error',['Failed to load '+(e.target.src||e.target.href)])}},true);
      window.addEventListener('unhandledrejection',function(e){var r=e.reason;send('error',['Unhandled promise rejection: '+(r&&(r.stack||r.message)||r)])});
    })();
    """

    init(root: String) {
        self.root = root
        let conf = WKWebViewConfiguration()
        conf.userContentController.addUserScript(WKUserScript(source: WebPage.tap, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        conf.preferences.setValue(true, forKey: "developerExtrasEnabled")
        web = WKWebView(frame: .zero, configuration: conf)
        address = UserDefaults.standard.string(forKey: "preview." + root) ?? ""
        super.init()
        conf.userContentController.add(self, name: "desk")
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        watch = [
            web.observe(\.canGoBack) { [weak self] v, _ in let b = v.canGoBack; Task { @MainActor in self?.canBack = b } },
            web.observe(\.canGoForward) { [weak self] v, _ in let b = v.canGoForward; Task { @MainActor in self?.canForward = b } },
            web.observe(\.isLoading) { [weak self] v, _ in let b = v.isLoading; Task { @MainActor in self?.loading = b } },
            web.observe(\.url) { [weak self] v, _ in let u = v.url; Task { @MainActor in if let u, let me = self { me.url = u; me.address = WebPage.shown(u, root: me.root) } } },
        ]
    }

    /// what the address bar says: the address without the noise, a file as its path in the folder
    static func shown(_ u: URL, root: String) -> String {
        if u.isFileURL { return Store.short(u.path, root: root) }
        return u.absoluteString.replacingOccurrences(of: "http://", with: "")
    }

    /// turn what was typed into somewhere to go: a file in the folder, a local server, or a site
    func resolve(_ raw: String) -> URL? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        if t.hasPrefix("http://") || t.hasPrefix("https://") || t.hasPrefix("file://") { return URL(string: t) }
        let path = t.hasPrefix("/") ? t : root + "/" + t
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue { return URL(fileURLWithPath: path) }
        let local = t.hasPrefix("localhost") || t.hasPrefix("127.") || t.hasPrefix("0.0.0.0") || t.hasPrefix("[::") || t.first == ":" || Int(t) != nil
        if Int(t) != nil { return URL(string: "http://localhost:" + t) }
        if t.first == ":" { return URL(string: "http://localhost" + t) }
        return URL(string: (local ? "http://" : "https://") + t.replacingOccurrences(of: "0.0.0.0", with: "localhost"))
    }

    func go(_ raw: String) {
        guard let u = resolve(raw) else { return }
        problem = nil
        url = u
        address = WebPage.shown(u, root: root)
        UserDefaults.standard.set(u.isFileURL ? u.path : u.absoluteString, forKey: "preview." + root)
        if u.isFileURL { web.loadFileURL(u, allowingReadAccessTo: URL(fileURLWithPath: root, isDirectory: true)) }
        else { web.load(URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData)) }
    }
    func reload() {
        problem = nil
        if web.url == nil, let u = url { go(u.isFileURL ? u.path : u.absoluteString) } else { web.reloadFromOrigin() }
    }
    func close() { web.stopLoading(); web.loadHTMLString("", baseURL: nil); url = nil; problem = nil; console = [] }
    var errors: Int { console.filter { $0.level == "error" }.count }

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any], let text = d["text"] as? String, !text.isEmpty else { return }
        if console.last?.text == text { return }
        console.append(ConsoleLine(level: d["level"] as? String ?? "error", text: text))
        if console.count > 200 { console.removeFirst(console.count - 200) }
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { console = []; problem = nil }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    private func failed(_ error: Error) {
        let e = error as NSError
        if e.code == NSURLErrorCancelled { return }
        switch e.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost: problem = "Nothing is answering at this address. Is the server running?"
        case NSURLErrorAppTransportSecurityRequiresSecureConnection: problem = "Plain http only works for servers on this Mac. Use https for anything else."
        case NSURLErrorTimedOut: problem = "The page took too long to answer."
        default: problem = e.localizedDescription
        }
    }
    /// a link that wants a new window opens in this one
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url { webView.load(URLRequest(url: u)) }
        return nil
    }
}

extension Store {
    func page(for dir: String) -> WebPage {
        if let p = pages[dir] { return p }
        let p = WebPage(root: dir)
        pages[dir] = p
        return p
    }

    /// show an address in the preview and bring the tab forward
    func openPreview(_ address: String) {
        guard let dir = directory else { return }
        page(for: dir).go(address)
        sideTab = .preview; sideOpen = true
    }

    /// the agent changed files: a page read from disk is stale now, and one that failed to load deserves another try
    func pageChanged(for sid: String) {
        guard let dir = sessions.first(where: { $0.id == root(of: sid) })?.directory, let p = pages[dir], let u = p.url else { return }
        if u.isFileURL || p.problem != nil { p.reload() }
    }

    nonisolated static let localURL = try! NSRegularExpression(pattern: #"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\])(?::\d{2,5})?(?:/[^\s'"<>)\]`]*)?"#)
    nonisolated static func strip(_ s: String) -> String { s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression) }
    /// addresses on this Mac that a piece of output mentions, in the order they appear
    nonisolated static func addresses(in text: String) -> [String] {
        let clean = strip(text)
        var out: [String] = []
        for m in localURL.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let r = Range(m.range, in: clean) else { continue }
            var u = String(clean[r]).replacingOccurrences(of: "0.0.0.0", with: "localhost").replacingOccurrences(of: "[::]", with: "localhost")
            while let last = u.last, ".,;:".contains(last) { u.removeLast() }
            if !out.contains(u) { out.append(u) }
        }
        return out
    }

    /// local addresses the agent's own commands printed in this session, newest first
    var seenAddresses: [String] {
        var out: [String] = []
        for m in currentMessages.reversed() {
            for b in m.blocks.reversed() {
                guard case .tool(let t) = b, t.name == "shell" || t.name == "bash" else { continue }
                for a in Store.addresses(in: t.output) where !out.contains(a) { out.append(a) }
                if out.count >= 4 { return out }
            }
        }
        return out
    }

    /// the script that starts the project's dev server, with the package manager the lockfile points at
    nonisolated static func devCommand(in dir: String) -> String? {
        guard let d = FileManager.default.contents(atPath: dir + "/package.json"), let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let scripts = obj["scripts"] as? [String: Any], let name = ["dev", "start", "serve", "preview"].first(where: { scripts[$0] != nil }) else { return nil }
        let has = { (f: String) in FileManager.default.fileExists(atPath: dir + "/" + f) }
        if has("pnpm-lock.yaml") { return "pnpm " + (name == "start" ? "start" : "run " + name) }
        if has("yarn.lock") { return "yarn " + name }
        if has("bun.lockb") || has("bun.lock") { return "bun run " + name }
        return name == "start" ? "npm start" : "npm run " + name
    }

    /// run the dev script through the engine, follow what it prints and open the first local address it mentions
    func startServer() {
        guard let dir = directory, servers[dir]?.running != true, let cmd = Store.devCommand(in: dir) else { return }
        Task {
            // the app starts with a bare PATH; a login shell brings in node, pnpm and whatever a version manager adds
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let wrapped = "\(shell) -lic 'export PYTHONUNBUFFERED=1; \(cmd.replacingOccurrences(of: "'", with: "'\\''"))'"
            let before = await Store.listening()
            guard let made = try? await engine.data("/api/shell", method: "POST", query: here(dir), json: ["command": wrapped, "cwd": dir, "metadata": ["source": "preview"]]) as? [String: Any],
                  let id = made["id"] as? String else { toast("Could not start \(cmd)."); return }
            servers[dir] = DevServer(id: id, command: cmd)
            var cursor = 0, tick = 0
            while servers[dir]?.id == id {
                try? await Task.sleep(nanoseconds: 500_000_000)
                tick += 1
                // some servers hold their first lines back when nobody is watching a terminal: look for the port instead
                if tick >= 6, tick <= 240, tick % 4 == 2, servers[dir]?.url == nil, let port = await Store.quietPort(since: before, in: dir), var s = servers[dir], s.id == id, s.url == nil {
                    s.url = "http://localhost:\(port)"
                    servers[dir] = s
                    if directory == dir, pages[dir]?.url == nil || pages[dir]?.problem != nil { page(for: dir).go(s.url!) }
                }
                if let o = try? await engine.data("/api/shell/\(id)/output", query: here(dir) + [("cursor", String(cursor))]) as? [String: Any] {
                    let text = o["output"] as? String ?? ""
                    cursor = o["cursor"] as? Int ?? cursor
                    if !text.isEmpty, var s = servers[dir], s.id == id {
                        s.log = String((s.log + Store.strip(text)).suffix(24_000))
                        if s.url == nil, let u = Store.addresses(in: s.log).first {
                            s.url = u
                            if directory == dir, pages[dir]?.url == nil || pages[dir]?.problem != nil { page(for: dir).go(u) }
                        }
                        servers[dir] = s
                    }
                }
                let info = try? await engine.data("/api/shell/\(id)", query: here(dir)) as? [String: Any]
                if let st = info?["status"] as? String, st != "running" {
                    if var s = servers[dir], s.id == id { s.running = false; servers[dir] = s; if s.url == nil { toast("\(cmd) stopped before it served anything. The log says why.") } }
                    break
                }
                if info == nil { if var s = servers[dir], s.id == id { s.running = false; servers[dir] = s }; break }
            }
        }
    }

    /// the ports this Mac listens on right now, by the process that holds them
    nonisolated static func listening() async -> [Int32: Set<Int>] {
        let r = await Run.tool("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"], in: nil, limit: 6)
        var out: [Int32: Set<Int>] = [:], pid: Int32 = 0
        for line in r.out.split(separator: "\n") {
            if line.hasPrefix("p") { pid = Int32(line.dropFirst()) ?? 0 }
            else if line.hasPrefix("n"), let port = line.split(separator: ":").last.flatMap({ Int($0) }) { out[pid, default: []].insert(port) }
        }
        return out
    }
    /// a port opened since `before` by a process working inside the folder
    nonisolated static func quietPort(since before: [Int32: Set<Int>], in dir: String) async -> Int? {
        let plain = { (p: String) in p.hasPrefix("/private/") ? String(p.dropFirst(8)) : p }
        let root = plain(dir)
        for (pid, ports) in await listening() {
            guard let port = ports.subtracting(before[pid] ?? []).min() else { continue }
            let cwd = await Run.tool("/usr/sbin/lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"], in: nil, limit: 4)
            if cwd.out.split(separator: "\n").contains(where: { $0.hasPrefix("n") && (plain(String($0.dropFirst())) == root || plain(String($0.dropFirst())).hasPrefix(root + "/")) }) { return port }
        }
        return nil
    }

    func stopServer() {
        guard let dir = directory, let s = servers[dir] else { return }
        servers[dir]?.running = false
        Task { _ = try? await engine.call("/api/shell/\(s.id)", method: "DELETE", query: here(dir)) }
    }

    /// what the page logged, handed to the agent as a task
    func sendConsole(_ page: WebPage) {
        let lines = page.console.filter { $0.level == "error" }.suffix(20).map { $0.text }
        guard !lines.isEmpty else { return }
        var text = lines.joined(separator: "\n")
        if text.count > 6000 { text = String(text.suffix(6000)) }
        draftText = "The page at \(page.address) logs these errors in the browser console:\n\n```\n\(text)\n```\n\nFind the cause and fix it."
    }
}

// MARK: the preview tab

struct WebHost: NSViewRepresentable {
    let page: WebPage
    func makeNSView(context: Context) -> WKWebView { page.web }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

enum Viewport: String, CaseIterable, Identifiable {
    case fill, phone, tablet
    var id: String { rawValue }
    var title: String { switch self { case .fill: "Fit the panel"; case .phone: "Phone · 390"; case .tablet: "Tablet · 820" } }
    var icon: String { switch self { case .fill: "rectangle"; case .phone: "iphone"; case .tablet: "ipad" } }
    var width: CGFloat? { switch self { case .fill: nil; case .phone: 390; case .tablet: 820 } }
}

struct PreviewView: View {
    @EnvironmentObject var store: Store
    @ObservedObject var page: WebPage
    @State private var drawer: Drawer?
    @State private var viewport: Viewport = .fill
    @FocusState private var typing: Bool
    enum Drawer { case console, server }

    var body: some View {
        let server = store.servers[page.root]
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                Button { page.web.goBack() } label: { Image(systemName: "chevron.left").font(.system(size: 11, weight: .medium)).foregroundStyle(page.canBack ? Theme.ink2 : Theme.dim) }.buttonStyle(Flat(pad: 5)).disabled(!page.canBack).help("Back")
                Button { page.web.goForward() } label: { Image(systemName: "chevron.right").font(.system(size: 11, weight: .medium)).foregroundStyle(page.canForward ? Theme.ink2 : Theme.dim) }.buttonStyle(Flat(pad: 5)).disabled(!page.canForward).help("Forward")
                Button { page.loading ? page.web.stopLoading() : page.reload() } label: { Image(systemName: page.loading ? "xmark" : "arrow.clockwise").font(.system(size: 10.5, weight: .medium)).foregroundStyle(page.url == nil ? Theme.dim : Theme.ink2) }.buttonStyle(Flat(pad: 5)).disabled(page.url == nil).help(page.loading ? "Stop" : "Reload  ⌘R")
                HStack(spacing: 6) {
                    Image(systemName: page.url?.isFileURL == true ? "doc" : page.url?.scheme == "https" ? "lock" : "globe").font(.system(size: 9.5)).foregroundStyle(Theme.dim)
                    TextField("localhost:3000, a file, or a site", text: $page.address)
                        .textFieldStyle(.plain).font(Theme.mono(11.5)).foregroundStyle(Theme.ink2).focused($typing)
                        .onSubmit { page.go(page.address); typing = false }
                    if page.loading { ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 10, height: 10) }
                }
                .padding(.horizontal, 9).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.well))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(typing ? Theme.line2 : Theme.line))
                .padding(.horizontal, 4)
                Menu {
                    ForEach(Viewport.allCases) { v in Button { viewport = v } label: { if v == viewport { Label(v.title, systemImage: "checkmark") } else { Text(v.title) } } }
                } label: { Image(systemName: viewport.icon).font(.system(size: 11.5)).foregroundStyle(viewport == .fill ? Theme.mute : Theme.ink).frame(width: 24, height: 22) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Width")
                if let server {
                    Button { drawer = drawer == .server ? nil : .server } label: {
                        HStack(spacing: 4) {
                            Circle().fill(server.running ? Theme.green : Theme.dim).frame(width: 5, height: 5)
                            Image(systemName: "server.rack").font(.system(size: 10.5))
                        }.foregroundStyle(drawer == .server ? Theme.ink : Theme.mute)
                    }.buttonStyle(Flat(pad: 5)).help(server.running ? "\(server.command) is running" : "\(server.command) stopped")
                }
                Button { drawer = drawer == .console ? nil : .console } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.bubble").font(.system(size: 11))
                        if page.errors > 0 { Text("\(page.errors)").font(Theme.sans(10.5, .medium)).monospacedDigit() }
                    }.foregroundStyle(page.errors > 0 ? Theme.red : drawer == .console ? Theme.ink : Theme.mute)
                }.buttonStyle(Flat(pad: 5)).help("Console")
                Button { if let u = page.url { NSWorkspace.shared.open(u) } } label: { Image(systemName: "arrow.up.forward.square").font(.system(size: 11.5)).foregroundStyle(page.url == nil ? Theme.dim : Theme.mute) }.buttonStyle(Flat(pad: 5)).disabled(page.url == nil).help("Open in the browser")
            }
            .padding(.horizontal, 8).frame(height: 36)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }

            ZStack {
                if page.url == nil { PreviewStart(page: page, showLog: { drawer = .server }) }
                else {
                    Color(hex: 0x101010)
                    WebHost(page: page)
                        .frame(maxWidth: viewport.width ?? .infinity)
                        .overlay { if viewport != .fill { Rectangle().strokeBorder(Theme.line2) } }
                        .opacity(page.problem == nil ? 1 : 0)
                    if let why = page.problem {
                        VStack(spacing: 10) {
                            Image(systemName: "bolt.horizontal.circle").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.dim)
                            Text("The page did not load").font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink2)
                            Text(why).font(Theme.sans(12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: 280)
                            HStack(spacing: 8) {
                                Button("Try again") { page.reload() }.buttonStyle(Secondary())
                                if server?.running != true, let cmd = Store.devCommand(in: page.root) { Button("Run \(cmd)") { store.startServer() }.buttonStyle(Primary()) }
                            }.padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.side)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let drawer {
                Rectangle().fill(Theme.line).frame(height: 1)
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text(drawer == .console ? "Console" : server?.command ?? "Server").font(drawer == .console ? Theme.sans(11.5, .medium) : Theme.mono(11, .medium)).foregroundStyle(Theme.ink2)
                        Spacer()
                        if drawer == .console, page.errors > 0 { Button("Hand to the agent") { store.sendConsole(page) }.buttonStyle(Secondary()) }
                        if drawer == .console, !page.console.isEmpty { Button { page.console = [] } label: { Image(systemName: "trash").font(.system(size: 10.5)).foregroundStyle(Theme.mute) }.buttonStyle(Flat(pad: 5)).help("Clear") }
                        if drawer == .server, server?.running == true { Button("Stop") { store.stopServer() }.buttonStyle(Secondary()) }
                        if drawer == .server, server?.running == false { Button("Start again") { store.startServer() }.buttonStyle(Secondary()) }
                        Button { self.drawer = nil } label: { Image(systemName: "chevron.down").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.mute) }.buttonStyle(Flat(pad: 5))
                    }
                    .padding(.horizontal, 10).frame(height: 36)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                if drawer == .console {
                                    if page.console.isEmpty { Text("Errors and warnings the page logs show up here.").font(Theme.sans(12)).foregroundStyle(Theme.dim).padding(10) }
                                    ForEach(page.console) { l in
                                        HStack(alignment: .top, spacing: 8) {
                                            Circle().fill(l.level == "error" ? Theme.red : Theme.amber).frame(width: 5, height: 5).padding(.top, 5)
                                            Text(l.text).font(Theme.mono(11)).foregroundStyle(l.level == "error" ? Theme.ink2 : Theme.mute).lineSpacing(2).textSelection(.enabled).lineLimit(8)
                                        }
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                    }
                                } else {
                                    Text((server?.log.isEmpty ?? true) ? "Nothing printed yet." : String(server!.log.suffix(8000)))
                                        .font(Theme.mono(11)).foregroundStyle(Theme.mute).lineSpacing(2).textSelection(.enabled).padding(10)
                                }
                                Color.clear.frame(height: 1).id("end")
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .onChange(of: server?.log.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                        .onChange(of: page.console.count) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                        .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
                .frame(height: 170)
                .background(Theme.bg)
            }
        }
    }
}

/// the preview before it shows anything: the ways to get a page into it
struct PreviewStart: View {
    @EnvironmentObject var store: Store
    @ObservedObject var page: WebPage
    var showLog: () -> Void
    var body: some View {
        let dir = page.root
        let server = store.servers[dir]
        let cmd = Store.devCommand(in: dir)
        let seen = ((server?.url).map { [$0] } ?? []) + store.seenAddresses.filter { $0 != server?.url }
        let index = ["index.html", "public/index.html", "dist/index.html"].first { FileManager.default.fileExists(atPath: dir + "/" + $0) }
        VStack(spacing: 10) {
            Image(systemName: "macwindow").font(.system(size: 22, weight: .light)).foregroundStyle(Theme.dim)
            Text("Preview").font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink2)
            Text("See what the agent is building next to the conversation. Errors the page logs can go straight back to it.")
                .font(Theme.sans(12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: 280)
            VStack(spacing: 6) {
                ForEach(seen.prefix(3), id: \.self) { a in
                    Way(icon: "dot.radiowaves.left.and.right", title: a.replacingOccurrences(of: "http://", with: ""), note: a == server?.url ? "started here" : "seen in this session") { page.go(a) }
                }
                if let cmd {
                    if server?.running == true {
                        Way(icon: "hourglass", title: cmd, note: server?.url == nil ? "starting…" : "running", busy: server?.url == nil, action: showLog)
                    } else {
                        Way(icon: "play", title: cmd, note: "start the dev server") { store.startServer() }
                    }
                }
                if let index { Way(icon: "doc", title: index, note: "open the file") { page.go(index) } }
                if seen.isEmpty, cmd == nil, index == nil {
                    Text("Type an address above, or ask the agent to start the app.").font(Theme.sans(12)).foregroundStyle(Theme.dim)
                }
            }
            .frame(maxWidth: 300).padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Way: View {
    var icon: String; var title: String; var note: String; var busy = false; var action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group { if busy { ProgressView().controlSize(.mini).scaleEffect(0.7) } else { Image(systemName: icon).font(.system(size: 11)).foregroundStyle(Theme.mute) } }.frame(width: 16)
                Text(title).font(Theme.mono(12)).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(note).font(Theme.sans(11.5)).foregroundStyle(Theme.dim).lineLimit(1)
            }
            .padding(.horizontal, 12).frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hover ? Theme.selected : Color.white.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(Quiet())
        .onHover { hover = $0 }
    }
}
