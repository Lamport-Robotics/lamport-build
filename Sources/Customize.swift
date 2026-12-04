import SwiftUI

/// what the agent can reach and what it knows, in one place: connectors, agents, memory
enum CustomizeTab: String, CaseIterable, Identifiable {
    case connectors, agents, memory
    var id: String { rawValue }
    var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var icon: String { switch self { case .connectors: "point.3.connected.trianglepath.dotted"; case .agents: "person.2"; case .memory: "bookmark" } }
}

struct Customize: View {
    @EnvironmentObject var store: Store
    var body: some View {
        let tab = store.customize ?? .connectors
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Customize").font(Theme.sans(11, .medium)).foregroundStyle(Theme.dim).padding(.horizontal, 10).padding(.bottom, 8)
                ForEach(CustomizeTab.allCases) { t in
                    Button { store.customize = t } label: {
                        HStack(spacing: 9) {
                            Image(systemName: t.icon).font(.system(size: 12)).foregroundStyle(t == tab ? Theme.ink : Theme.mute).frame(width: 16)
                            Text(t.title).font(Theme.sans(13, t == tab ? .medium : .regular)).foregroundStyle(t == tab ? Theme.ink : Theme.ink2)
                            Spacer()
                            if let n = count(t) { Text("\(n)").font(Theme.sans(11)).foregroundStyle(Theme.dim).monospacedDigit() }
                        }
                        .padding(.horizontal, 10).frame(height: 32)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(t == tab ? Theme.selected : .clear))
                        .contentShape(Rectangle())
                    }.buttonStyle(Quiet())
                }
                Spacer()
                Button { store.customize = nil } label: { Text("Done").frame(maxWidth: .infinity) }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 10).padding(.vertical, 18)
            .frame(width: 186)
            .background(Theme.bg)
            Rectangle().fill(Theme.line).frame(width: 1)
            Group {
                switch tab {
                case .connectors: ConnectorsPage()
                case .agents: AgentsPage()
                case .memory: MemoryPage()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.main)
        }
        .frame(width: 860, height: 600)
    }
    func count(_ t: CustomizeTab) -> Int? {
        switch t {
        case .connectors: let n = store.connectors.filter { $0.status == .connected }.count; return n > 0 ? n : nil
        case .agents: let n = store.agents.filter(\.custom).count; return n > 0 ? n : nil
        case .memory: return nil
        }
    }
}

// MARK: forms over a page

private struct CloseKey: EnvironmentKey { static let defaultValue: () -> Void = {} }
extension EnvironmentValues {
    /// closes the card a form sits in
    var close: () -> Void { get { self[CloseKey.self] } set { self[CloseKey.self] = newValue } }
}

/// the dimmed backdrop and the raised card a form sits in, inside the window instead of a system sheet
struct Card<Content: View>: View {
    var close: () -> Void
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack {
            Color.black.opacity(0.55).contentShape(Rectangle()).onTapGesture(perform: close)
            content()
                .environment(\.close, close)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.line2))
                .shadow(color: .black.opacity(0.5), radius: 30, y: 12)
        }
        .transition(.opacity)
    }
}

extension View {
    func card<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        overlay { if isPresented.wrappedValue { Card(close: { withAnimation(.easeOut(duration: 0.14)) { isPresented.wrappedValue = false } }, content: content) } }
    }
    func card<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        overlay { if let it = item.wrappedValue { Card(close: { withAnimation(.easeOut(duration: 0.14)) { item.wrappedValue = nil } }) { content(it) }.id(it.id) } }
    }
}

// MARK: the pieces the three pages are built from

/// a page's title, the sentence that says what it is for, and its one action
struct PageHead<Trailing: View>: View {
    var title: String; var text: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(Theme.sans(19, .medium)).foregroundStyle(Theme.ink)
                Text(text).font(Theme.sans(12.5)).foregroundStyle(Theme.mute).lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 470, alignment: .leading)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 18)
    }
}

/// a titled list set into one rounded card
struct Panel<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.sans(11, .medium)).foregroundStyle(Theme.dim).padding(.leading, 2)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.025)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.line))
        }
    }
}

struct Hair: View {
    var body: some View { Rectangle().fill(Theme.line).frame(height: 1).padding(.leading, 54) }
}

/// the small square a row starts with
struct Glyph: View {
    var icon: String
    var body: some View {
        Image(systemName: icon).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

/// a labelled one-line input in the desk's own dress
struct Field: View {
    var title: String
    @Binding var text: String
    var hint = ""
    var mono = false
    var secure = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(Theme.sans(11.5, .medium)).foregroundStyle(Theme.mute)
            Group {
                if secure { SecureField(hint, text: $text) } else { TextField(hint, text: $text) }
            }
            .textFieldStyle(.plain).font(mono ? Theme.mono(12) : Theme.sans(12.5)).foregroundStyle(Theme.ink).focused($focused)
            .padding(.horizontal, 10).frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.well))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(focused ? Theme.line2 : Theme.line))
        }
    }
}
