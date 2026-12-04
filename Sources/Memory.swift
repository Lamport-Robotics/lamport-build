import SwiftUI
import AppKit

/// notes the agent starts every session with: one file in the project, one for every project.
/// they are plain AGENTS.md files, so other tools and teammates read the same thing
enum MemoryScope: String, CaseIterable, Identifiable {
    case project, everywhere
    var id: String { rawValue }
    var title: String { self == .project ? "This project" : "Every project" }
}

extension Store {
    static let memoryName = "AGENTS.md"
    static let guideName = "memory-guide.md"

    func memoryURL(_ scope: MemoryScope) -> URL? {
        switch scope {
        case .project: return directory.map { URL(fileURLWithPath: $0).appendingPathComponent(Store.memoryName) }
        case .everywhere: return configDir?.appendingPathComponent(Store.memoryName)
        }
    }
    func readMemory(_ scope: MemoryScope) -> String {
        memoryURL(scope).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }
    @discardableResult
    func writeMemory(_ scope: MemoryScope, _ text: String) -> Bool {
        guard let url = memoryURL(scope) else { return false }
        do {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try (text.hasSuffix("\n") ? text : text + "\n").write(to: url, atomically: true, encoding: .utf8)
            }
            return true
        } catch { toast(error.localizedDescription); return false }
    }

    /// add one line to the notes, from the composer's # shortcut
    func remember(_ line: String, scope: MemoryScope) {
        let note = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return }
        guard memoryURL(scope) != nil else { toast("Open a folder first."); return }
        var text = readMemory(scope)
        if text.isEmpty { text = scope == .project ? "# Project notes\n\n" : "# Notes for every project\n\n" }
        if !text.hasSuffix("\n") { text += "\n" }
        text += "- " + note + "\n"
        if writeMemory(scope, text) { toast(scope == .project ? "Remembered for this project" : "Remembered for every project") }
    }

    /// the agent keeps the notes up itself when asked to remember something. that takes one standing instruction, kept in a
    /// file beside the engine's settings and named in them; turning the setting off takes both away again
    func pinMemoryGuide() async {
        guard let dir = configDir else { return }
        let file = dir.appendingPathComponent(Store.guideName)
        let on = UserDefaults.standard.object(forKey: "memoryGuide") as? Bool ?? true
        if on {
            let global = dir.appendingPathComponent(Store.memoryName).path
            let text = """
            # Notes that last between sessions

            Lasting notes live in AGENTS.md files. The one at the root of the project is about that project. The one at \(global) applies to every project.

            When the user asks you to remember something, or states a lasting preference or a convention of the project, add one short bullet to the file it belongs in. Create the file if it is missing. Change an existing bullet instead of adding one that contradicts it. Keep each note brief and factual. Never write secrets, keys or tokens into these files. Say in one line what you saved and where.
            """
            if (try? String(contentsOf: file, encoding: .utf8)) != text { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); try? text.write(to: file, atomically: true, encoding: .utf8) }
        }
        await editConfig { c in
            var list = (c["instructions"] as? [String] ?? []).filter { !$0.hasSuffix("/" + Store.guideName) }
            if on { list.append(file.path) }
            c["instructions"] = list.isEmpty ? nil : list
        }
        if !on { try? FileManager.default.removeItem(at: file) }
    }
}

// MARK: the memory page

struct MemoryPage: View {
    @EnvironmentObject var store: Store
    @State private var scope: MemoryScope = .project
    @State private var text = ""
    @State private var saved = ""
    @AppStorage("memoryGuide") private var guide = true
    var dirty: Bool { text != saved }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PageHead(title: "Memory", text: "Notes the agent reads at the start of every session: how the project is built, what you prefer, what to leave alone. Type # in the composer to add a line, or ask the agent to remember something.") {
                if store.directory != nil, scope == .project, saved.isEmpty {
                    Button { store.customize = nil; store.draftText = "/init" } label: { Label("Draft from the code", systemImage: "wand.and.stars") }.buttonStyle(Secondary()).help("The agent reads the project and writes a first version")
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Picker("", selection: $scope) { ForEach(MemoryScope.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    if let url = store.memoryURL(scope) {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: url.path) ? url : url.deletingLastPathComponent()]) } label: {
                            Text(Store.short(url.path)).font(Theme.mono(11)).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(Quiet()).help("Show in Finder")
                    }
                    Spacer()
                    if dirty { Button("Revert") { text = saved }.buttonStyle(Secondary()) }
                    Button("Save") { save() }.buttonStyle(Primary()).keyboardShortcut("s", modifiers: .command).disabled(!dirty).opacity(dirty ? 1 : 0.45)
                }
                if scope == .project, store.directory == nil {
                    Empty(icon: "folder", title: "No folder", text: "Open a folder to keep notes for it.")
                } else {
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $text).font(Theme.mono(12.5)).foregroundStyle(Theme.ink).lineSpacing(3).scrollContentBackground(.hidden).padding(10)
                        if text.isEmpty {
                            Text(scope == .project ? "- Run the tests with pnpm test before saying the work is done\n- The API lives in api/, the web app in web/\n- Never touch the migrations folder by hand"
                                 : "- Keep answers short\n- Prefer small commits with lowercase subjects\n- Ask before adding a dependency")
                                .font(Theme.mono(12.5)).foregroundStyle(Theme.dim).lineSpacing(3).padding(.horizontal, 15).padding(.vertical, 10).allowsHitTesting(false)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.well))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.line))
                }
                Toggle(isOn: $guide) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Let the agent keep these notes").font(Theme.sans(12.5)).foregroundStyle(Theme.ink2)
                        Text("When you say “remember that…”, it adds a line to the right file and tells you what it saved.").font(Theme.sans(11.5)).foregroundStyle(Theme.dim)
                    }
                }
                .toggleStyle(.switch).controlSize(.mini)
                .onChange(of: guide) { _, _ in Task { await store.pinMemoryGuide() } }
            }
            .padding(.horizontal, 24).padding(.bottom, 20)
        }
        .onAppear { if store.directory == nil { scope = .everywhere }; load() }
        .onChange(of: scope) { old, _ in if dirty { store.writeMemory(old, text) }; load() }
    }
    func load() { saved = store.readMemory(scope); text = saved }
    func save() { if store.writeMemory(scope, text) { saved = text; store.toast("Saved") } }
}
