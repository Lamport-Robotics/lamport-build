import SwiftUI
import AppKit

/// one check on a pull request: a CI job, or a status another service reports
struct Check: Identifiable, Equatable {
    enum State { case passed, failed, running, queued, skipped }
    let id: String
    let name: String
    let workflow: String
    let state: State
    let url: String?
    let started: Date?
    let ended: Date?
    /// the Actions run and job behind it, when the check is one
    var run: (run: String, job: String)? {
        guard let url, let re = try? NSRegularExpression(pattern: #"/actions/runs/(\d+)/job/(\d+)"#),
              let m = re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
              let a = Range(m.range(at: 1), in: url), let b = Range(m.range(at: 2), in: url) else { return nil }
        return (String(url[a]), String(url[b]))
    }
    var took: String? {
        guard let started else { return nil }
        let s = Int((ended ?? Date()).timeIntervalSince(started))
        return s < 60 ? "\(max(s, 0))s" : "\(s / 60)m \(s % 60)s"
    }
}

struct PullRequest: Equatable {
    let number: Int
    let title: String
    let url: String
    let state: String          // OPEN, MERGED, CLOSED
    let draft: Bool
    let review: String         // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, ""
    let mergeable: String      // MERGEABLE, CONFLICTING, UNKNOWN
    let head: String
    let base: String
    let additions: Int
    let deletions: Int
    let files: Int
    let checks: [Check]

    var failed: [Check] { checks.filter { $0.state == .failed } }
    var pending: [Check] { checks.filter { $0.state == .running || $0.state == .queued } }
    var passed: Int { checks.filter { $0.state == .passed || $0.state == .skipped }.count }
    enum Verdict { case none, running, failed, passed }
    var verdict: Verdict { checks.isEmpty ? .none : !failed.isEmpty ? .failed : !pending.isEmpty ? .running : .passed }
    var isOpen: Bool { state == "OPEN" }
}

/// what the pull request panel has to say about the folder's branch
enum PullState: Equatable {
    case unknown
    case noGit
    case noRemote
    case noCLI
    case signedOut
    /// the branch has no pull request yet
    case none(branch: String, isDefault: Bool)
    case open(PullRequest)
    case trouble(String)
    var request: PullRequest? { if case .open(let p) = self { p } else { nil } }
}

extension Store {
    static let pullFields = "number,title,url,state,isDraft,reviewDecision,mergeable,headRefName,baseRefName,additions,deletions,changedFiles,statusCheckRollup"

    /// ask GitHub about the branch through the gh command line: it already holds the member's sign-in, so the app keeps no token
    func refreshPull() async {
        guard let dir = directory else { pull = .unknown; return }
        guard FileManager.default.fileExists(atPath: dir + "/.git") || branch != nil else { pull = .noGit; return }
        guard let gh = Run.find("gh") else { pull = .noCLI; return }
        let r = await Run.tool(gh, ["pr", "view", "--json", Store.pullFields], in: dir)
        guard directory == dir else { return }
        if r.ok, let d = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any], let p = Store.pull(d) {
            let before = pull.request
            pull = .open(p)
            announce(p, after: before)
            return
        }
        let err = r.err.lowercased()
        if err.contains("no pull requests found") {
            let b = branch ?? ""
            let def = await Run.tool(gh, ["repo", "view", "--json", "defaultBranchRef", "-q", ".defaultBranchRef.name"], in: dir)
            guard directory == dir else { return }
            pull = .none(branch: b, isDefault: def.ok && def.out.trimmingCharacters(in: .whitespacesAndNewlines) == b)
        } else if err.contains("not a git repository") { pull = .noGit }
        else if err.contains("no git remotes") || err.contains("none of the git remotes") || err.contains("could not determine") || err.contains("no default remote") { pull = .noRemote }
        else if err.contains("gh auth login") || err.contains("not logged in") || err.contains("authentication") { pull = .signedOut }
        else if err.contains("could not resolve host") || err.contains("timeout") || err.contains("connection") { if pull.request == nil { pull = .trouble("GitHub is not reachable right now.") } }
        else { pull = .trouble(r.err.components(separatedBy: "\n").first { !$0.isEmpty } ?? "GitHub did not answer.") }
    }

    nonisolated static func pull(_ d: [String: Any]) -> PullRequest? {
        guard let n = d["number"] as? Int, let url = d["url"] as? String else { return nil }
        let iso = ISO8601DateFormatter()
        func date(_ v: Any?) -> Date? { (v as? String).flatMap { $0.hasPrefix("0001") ? nil : iso.date(from: $0) } }
        var seen: [String: Int] = [:]
        let checks: [Check] = ((d["statusCheckRollup"] as? [[String: Any]]) ?? []).map { c in
            let name = (c["name"] ?? c["context"]) as? String ?? "check"
            let state: Check.State
            if let s = c["state"] as? String {       // a commit status
                state = s == "SUCCESS" ? .passed : s == "PENDING" || s == "EXPECTED" ? .running : .failed
            } else {
                switch (c["status"] as? String ?? "", c["conclusion"] as? String ?? "") {
                case ("COMPLETED", "SUCCESS"): state = .passed
                case ("COMPLETED", "SKIPPED"), ("COMPLETED", "NEUTRAL"): state = .skipped
                case ("COMPLETED", _): state = .failed
                case ("IN_PROGRESS", _): state = .running
                default: state = .queued
                }
            }
            let key = (c["workflowName"] as? String ?? "") + "/" + name
            seen[key, default: 0] += 1
            return Check(id: key + "#\(seen[key]!)", name: name, workflow: c["workflowName"] as? String ?? "", state: state, url: (c["detailsUrl"] ?? c["targetUrl"]) as? String, started: date(c["startedAt"]), ended: date(c["completedAt"]))
        }
        let order: [Check.State: Int] = [.failed: 0, .running: 1, .queued: 2, .passed: 3, .skipped: 4]
        return PullRequest(number: n, title: d["title"] as? String ?? "", url: url, state: d["state"] as? String ?? "OPEN", draft: d["isDraft"] as? Bool ?? false,
                           review: d["reviewDecision"] as? String ?? "", mergeable: d["mergeable"] as? String ?? "UNKNOWN", head: d["headRefName"] as? String ?? "", base: d["baseRefName"] as? String ?? "",
                           additions: d["additions"] as? Int ?? 0, deletions: d["deletions"] as? Int ?? 0, files: d["changedFiles"] as? Int ?? 0,
                           checks: checks.sorted { (order[$0.state] ?? 9, $0.name) < (order[$1.state] ?? 9, $1.name) })
    }

    /// say so once when the checks settle: this is the moment someone waiting on CI wants to hear about
    private func announce(_ p: PullRequest, after before: PullRequest?) {
        guard let before, before.number == p.number, before.verdict == .running, p.verdict != .running else { return }
        let text = p.verdict == .failed ? "Checks failed on #\(p.number): \(p.failed.map(\.name).prefix(2).joined(separator: ", "))" : "Checks passed on #\(p.number)"
        toast(text)
        if !NSApp.isActive { NSApp.dockTile.badgeLabel = p.verdict == .failed ? "!" : "✓"; NSApp.requestUserAttention(.informationalRequest) }
    }

    /// keep the pull request current: often while checks run, rarely when nothing is moving, not at all in the background with nothing pending
    func watchPull() {
        pullTask?.cancel()
        pullTask = Task {
            while !Task.isCancelled {
                let waiting = pull.request?.verdict == .running
                try? await Task.sleep(nanoseconds: UInt64(waiting ? 15 : 75) * 1_000_000_000)
                guard !Task.isCancelled, directory != nil else { continue }
                if case .noGit = pull { continue }
                if case .noCLI = pull { continue }
                if NSApp.isActive || waiting { await refreshPull() }
            }
        }
    }

    // MARK: handing CI and review back to the agent

    /// the tail of each failing job's log, where the error is
    func failureLogs(_ p: PullRequest) async -> String {
        guard let dir = directory, let gh = Run.find("gh") else { return "" }
        var out = "", runs = Set<String>()
        for c in p.failed.prefix(3) {
            guard let r = c.run, runs.insert(r.job).inserted else { continue }
            let log = await Run.tool(gh, ["run", "view", r.run, "--job", r.job, "--log-failed"], in: dir, limit: 45)
            guard log.ok, !log.out.isEmpty else { continue }
            // each line is "job<TAB>step<TAB>timestamp text"; keep the text, and the last stretch of it
            let lines = log.out.components(separatedBy: "\n").map { l -> String in
                let parts = l.components(separatedBy: "\t")
                let text = parts.count >= 3 ? parts[2...].joined(separator: "\t") : l
                return text.replacingOccurrences(of: #"^\d{4}-\d\d-\d\dT[\d:.]+Z "#, with: "", options: .regularExpression)
            }.filter { !$0.isEmpty }
            // the runner marks what broke; the lines before it say why. without a mark, the end of the log is the best guess
            let cut: ArraySlice<String>
            if let e = lines.lastIndex(where: { $0.contains("##[error]") }) { cut = lines[max(0, e - 50)...min(lines.count - 1, e + 3)] } else { cut = lines.suffix(60) }
            var tail = cut.joined(separator: "\n")
            if tail.count > 4000 { tail = String(tail.suffix(4000)) }
            out += "\n\(c.name):\n```\n\(tail)\n```\n"
        }
        return out
    }

    func fixChecks() {
        guard let p = pull.request, !p.failed.isEmpty else { return }
        toast("Reading the failing logs")
        Task {
            let logs = await failureLogs(p)
            let names = p.failed.map { $0.workflow.isEmpty ? $0.name : "\($0.workflow) / \($0.name)" }.joined(separator: ", ")
            draftText = "CI is failing on pull request #\(p.number) (\(p.title)). Failing checks: \(names).\n" + (logs.isEmpty ? "\nLook up the failing run with `gh run view --log-failed`, " : logs + "\nFind the cause, ") + "fix it, and run the same checks locally before you finish. Do not push until I say so."
        }
    }

    func addressReview() {
        guard let p = pull.request, let dir = directory, let gh = Run.find("gh") else { return }
        toast("Reading the review")
        Task {
            let r = await Run.tool(gh, ["pr", "view", String(p.number), "--json", "reviews,comments"], in: dir)
            let inline = await Run.tool(gh, ["api", "repos/{owner}/{repo}/pulls/\(p.number)/comments", "--paginate"], in: dir)
            var notes: [String] = []
            if let d = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any] {
                for v in (d["reviews"] as? [[String: Any]] ?? []) + (d["comments"] as? [[String: Any]] ?? []) {
                    let body = (v["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { continue }
                    let who = (v["author"] as? [String: Any])?["login"] as? String ?? "reviewer"
                    notes.append("- \(who)\((v["state"] as? String).map { " (\($0.lowercased().replacingOccurrences(of: "_", with: " ")))" } ?? ""): \(body)")
                }
            }
            if let list = (try? JSONSerialization.jsonObject(with: Data(inline.out.utf8))) as? [[String: Any]] {
                for v in list {
                    let body = (v["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { continue }
                    let who = (v["user"] as? [String: Any])?["login"] as? String ?? "reviewer"
                    let line = (v["line"] ?? v["original_line"]) as? Int
                    notes.append("- \(who) on \(v["path"] as? String ?? "?")\(line.map { ":\($0)" } ?? ""): \(body)")
                }
            }
            guard !notes.isEmpty else { toast("No review comments on #\(p.number) yet."); return }
            var text = notes.suffix(30).joined(separator: "\n")
            if text.count > 9000 { text = String(text.suffix(9000)) }
            draftText = "Review comments on pull request #\(p.number) (\(p.title)):\n\n\(text)\n\nGo through them one by one. Make the change where the comment is right, and tell me where you disagree and why. Do not push until I say so."
        }
    }

    func startPull(isDefault: Bool) {
        draftText = (isDefault ? "Put the current changes on a new branch with a short descriptive name, commit them" : "Commit the current changes")
            + ", push the branch and open a pull request with `gh pr create`. Show me the title and the description first and wait for my go before you push."
    }
}

// MARK: the pull request tab

struct PullView: View {
    @EnvironmentObject var store: Store
    var body: some View {
        switch store.pull {
        case .unknown: Empty(icon: "pull", title: "Checking the branch", text: "Looking for a pull request on GitHub.")
        case .noGit: Empty(icon: "arrow.triangle.branch", title: "Not a git repository", text: "A pull request and its checks show up here once the folder is under git and on GitHub.")
        case .noRemote: Empty(icon: "icloud.slash", title: "Not on GitHub yet", text: "This repository has no GitHub remote. Push it there and its pull requests show up here.")
        case .noCLI: Hint(icon: "terminal", title: "GitHub's command line is missing", text: "The pull request panel reads GitHub through gh, so the app never holds your token. Install it, then sign in.", code: "brew install gh && gh auth login")
        case .signedOut: Hint(icon: "person.crop.circle.badge.questionmark", title: "Sign in to GitHub", text: "gh is installed but not signed in. Run this in the terminal tab, then come back.", code: "gh auth login")
        case .trouble(let why): Empty(icon: "wifi.exclamationmark", title: "Could not read the pull request", text: why)
        case .none(let branch, let isDefault):
            VStack(spacing: 12) {
                Symbol("pull", size: 22, weight: .light).foregroundStyle(Theme.dim)
                Text("No pull request for \(branch.isEmpty ? "this branch" : branch)").font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink2)
                Text(isDefault ? "You are on the default branch. The agent can move the changes to a new branch and open one."
                     : "When the work is ready, the agent can commit it, push the branch and open one. It shows you the description first.")
                    .font(Theme.sans(12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: 280)
                Button("Open a pull request") { store.startPull(isDefault: isDefault) }.buttonStyle(Primary()).padding(.top, 4)
                    .disabled(store.current == nil && store.draftProject == nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .open(let p): PullDetail(pr: p)
        }
    }
}

/// an empty tab that ends in a command to copy
struct Hint: View {
    @EnvironmentObject var store: Store
    var icon: String; var title: String; var text: String; var code: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 22, weight: .light)).foregroundStyle(Theme.dim)
            Text(title).font(Theme.sans(13, .medium)).foregroundStyle(Theme.ink2)
            Text(text).font(Theme.sans(12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: 290)
            HStack(spacing: 8) {
                Text(code).font(Theme.mono(11.5)).foregroundStyle(Theme.ink2).textSelection(.enabled)
                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(code, forType: .string); store.toast("Copied") } label: { Image(systemName: "doc.on.doc").font(.system(size: 10.5)).foregroundStyle(Theme.mute) }.buttonStyle(Flat(pad: 4)).help("Copy")
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.well))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.line))
            .padding(.top, 4)
            Button("Check again") { Task { await store.refreshPull() } }.buttonStyle(Secondary()).padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PullDetail: View {
    @EnvironmentObject var store: Store
    var pr: PullRequest
    var state: (String, Color, String) {
        if pr.state == "MERGED" { return ("Merged", Color(hex: 0xb392f0), "arrow.triangle.merge") }
        if pr.state == "CLOSED" { return ("Closed", Theme.red, "xmark.circle") }
        if pr.draft { return ("Draft", Theme.mute, "circle.dashed") }
        return ("Open", Theme.green, "pull")
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Symbol(state.2, size: 10.5, weight: .medium)
                            Text(state.0).font(Theme.sans(11.5, .medium))
                        }
                        .foregroundStyle(state.1).padding(.horizontal, 8).frame(height: 22)
                        .background(Capsule().fill(state.1.opacity(0.13)))
                        Text(verbatim: "#\(pr.number)").font(Theme.mono(12)).foregroundStyle(Theme.mute)
                        Spacer()
                        Button { if let u = URL(string: pr.url) { NSWorkspace.shared.open(u) } } label: {
                            HStack(spacing: 5) { Text("GitHub"); Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)) }.font(Theme.sans(12)).foregroundStyle(Theme.ink2)
                        }.buttonStyle(Flat(pad: 7))
                    }
                    Text(pr.title).font(Theme.sans(15, .medium)).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(pr.head).font(Theme.mono(11)).foregroundStyle(Theme.ink2).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "arrow.right").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.dim)
                        Text(pr.base).font(Theme.mono(11)).foregroundStyle(Theme.mute).lineLimit(1)
                        Spacer(minLength: 6)
                        Text("\(pr.files) file\(pr.files == 1 ? "" : "s")").foregroundStyle(Theme.dim)
                        Text("+\(pr.additions)").foregroundStyle(Theme.green)
                        Text("−\(pr.deletions)").foregroundStyle(Theme.red)
                    }
                    .font(Theme.sans(11.5)).monospacedDigit()
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.025)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))

                if pr.isOpen, pr.mergeable == "CONFLICTING" || pr.review == "CHANGES_REQUESTED" || pr.review == "APPROVED" {
                    VStack(spacing: 0) {
                        if pr.mergeable == "CONFLICTING" {
                            Fact(icon: "exclamationmark.triangle", color: Theme.amber, text: "Conflicts with \(pr.base)", action: "Resolve") {
                                store.draftText = "Pull request #\(pr.number) conflicts with \(pr.base). Merge \(pr.base) into this branch, resolve the conflicts keeping both sides' intent, and run the tests. Do not push until I say so."
                            }
                        }
                        if pr.review == "CHANGES_REQUESTED" { Fact(icon: "text.bubble", color: Theme.amber, text: "Changes requested", action: "Address") { store.addressReview() } }
                        if pr.review == "APPROVED" { Fact(icon: "checkmark.seal", color: Theme.green, text: "Approved", action: nil) {} }
                    }
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.025)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
                }

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Verdict(verdict: pr.verdict)
                        Text(summary).font(Theme.sans(12.5, .medium)).foregroundStyle(Theme.ink)
                        Spacer()
                        if !pr.failed.isEmpty { Button("Fix with the agent") { store.fixChecks() }.buttonStyle(Primary()) }
                        Button { Task { await store.refreshPull() } } label: { Image(systemName: "arrow.clockwise").font(.system(size: 11)).foregroundStyle(Theme.mute) }.buttonStyle(Flat(pad: 6)).help("Refresh")
                    }
                    .padding(.horizontal, 14).frame(height: 46)
                    if !pr.checks.isEmpty { Rectangle().fill(Theme.line).frame(height: 1) }
                    ForEach(pr.checks) { c in CheckRow(check: c) }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.025)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))

                if pr.isOpen, pr.review != "CHANGES_REQUESTED" {
                    Button { store.addressReview() } label: { Label("Hand the review comments to the agent", systemImage: "text.bubble").font(Theme.sans(12)).foregroundStyle(Theme.mute) }.buttonStyle(Flat(pad: 7))
                }
            }
            .padding(12)
        }
    }
    var summary: String {
        switch pr.verdict {
        case .none: "No checks on this pull request"
        case .failed: "\(pr.failed.count) of \(pr.checks.count) checks failed"
        case .running: "\(pr.passed) of \(pr.checks.count) checks done"
        case .passed: pr.checks.count == 1 ? "The check passed" : "All \(pr.checks.count) checks passed"
        }
    }
}

struct Fact: View {
    var icon: String; var color: Color; var text: String; var action: String?; var run: () -> Void
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 11.5)).foregroundStyle(color).frame(width: 16)
            Text(text).font(Theme.sans(12.5)).foregroundStyle(Theme.ink2)
            Spacer()
            if let action { Button(action, action: run).buttonStyle(Secondary()) }
        }
        .padding(.horizontal, 14).frame(height: 42)
    }
}

/// the one glyph that says how the checks stand
struct Verdict: View {
    var verdict: PullRequest.Verdict
    var size: CGFloat = 12
    var body: some View {
        switch verdict {
        case .none: Image(systemName: "circle.dotted").font(.system(size: size)).foregroundStyle(Theme.dim)
        case .running: ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: size, height: size)
        case .failed: Image(systemName: "xmark.circle.fill").font(.system(size: size)).foregroundStyle(Theme.red)
        case .passed: Image(systemName: "checkmark.circle.fill").font(.system(size: size)).foregroundStyle(Theme.green)
        }
    }
}

struct CheckRow: View {
    var check: Check
    @State private var hover = false
    var body: some View {
        Button { if let u = check.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(u) } } label: {
            HStack(spacing: 9) {
                Group {
                    switch check.state {
                    case .passed: Image(systemName: "checkmark").foregroundStyle(Theme.green)
                    case .failed: Image(systemName: "xmark").foregroundStyle(Theme.red)
                    case .skipped: Image(systemName: "minus").foregroundStyle(Theme.dim)
                    case .queued: Image(systemName: "clock").foregroundStyle(Theme.dim)
                    case .running: ProgressView().controlSize(.mini).scaleEffect(0.65)
                    }
                }
                .font(.system(size: 10, weight: .semibold)).frame(width: 16, height: 16)
                Text(check.name).font(Theme.sans(12.5)).foregroundStyle(check.state == .skipped ? Theme.mute : Theme.ink2).lineLimit(1)
                if !check.workflow.isEmpty, check.workflow != check.name { Text(check.workflow).font(Theme.sans(11.5)).foregroundStyle(Theme.dim).lineLimit(1) }
                Spacer(minLength: 6)
                if hover, check.url != nil { Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.mute) }
                else if let t = check.took, check.state != .queued, check.state != .skipped { Text(t).font(Theme.sans(11)).foregroundStyle(Theme.dim).monospacedDigit() }
            }
            .padding(.horizontal, 14).frame(height: 34)
            .background(hover ? Theme.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(Quiet())
        .onHover { hover = $0 }
    }
}
