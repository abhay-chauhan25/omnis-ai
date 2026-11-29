import OmnisCore
import SwiftUI

/// The Connections page: what OMNIS can reach, and the user's own shortcuts added as tools.
struct ConnectionsView: View {
    @ObservedObject var model: DashboardModel
    @ObservedObject var chat: ChatModel

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                intro
                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 18) { yours; add }.frame(maxWidth: .infinity)
                    VStack(spacing: 18) { builtIn; servers }.frame(minWidth: 300, maxWidth: 380)
                }
            }
            .padding(.bottom, 20)
        }
        .onAppear { model.loadConnections() }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Connections").font(.system(size: 22, weight: .semibold))
            Text("Add something new for OMNIS to use without changing OMNIS itself. A connection only points at a shortcut you have already made in the Shortcuts app. It gets none of your Mac's permissions, and every rule still applies: previews, and no actions from a chat that holds a file, an email or a web page.")
                .font(.system(size: 13)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true).frame(maxWidth: 760, alignment: .leading)
        }
    }

    private func box<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.mono(11)).tracking(1.5).foregroundStyle(Ink.muted)
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Ink.panel))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Ink.line))
    }

    private var yours: some View {
        box("YOUR CONNECTIONS") {
            if model.connections.isEmpty {
                Text("None yet. Add one below.").font(.system(size: 13)).foregroundStyle(Ink.faint)
            }
            ForEach(model.connections) { item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.shortcut).font(.system(size: 14, weight: .medium))
                        Spacer(minLength: 12)
                        Button("Remove") { model.removeConnection(item.id) }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Ink.muted)
                    }
                    Text(item.purpose).font(.system(size: 12.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        tag(item.confirms ? "Asks first" : "Runs at once", strong: !item.confirms)
                        if !item.input.isEmpty { tag("Takes: \(item.input)", strong: false) }
                        if item.readsResult { tag("Result goes to Claude", strong: true) }
                    }
                }
                .padding(.vertical, 6)
                if item.id != model.connections.last?.id { Rectangle().fill(Ink.line).frame(height: 1) }
            }
        }
    }

    private func tag(_ text: String, strong: Bool) -> some View {
        Text(text).font(.mono(10)).foregroundStyle(strong ? Ink.gold : Ink.muted)
            .padding(.horizontal, 7).padding(.vertical, 3).background(Capsule().fill(Color.white.opacity(0.05)))
    }

    private var add: some View {
        box("ADD A SHORTCUT") {
            if model.shortcutNames.isEmpty {
                Text("No shortcuts were found. Make one in the Shortcuts app first, then come back.").font(.system(size: 13)).foregroundStyle(Ink.faint)
            } else {
                field("Shortcut") {
                    Picker("", selection: $model.draftConnection.shortcut) {
                        Text("Choose\u{2026}").tag("")
                        ForEach(model.shortcutNames, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(maxWidth: 320, alignment: .leading)
                }
                field("What it does") {
                    TextField("Turns the desk lamp on or off", text: $model.draftConnection.purpose, axis: .vertical)
                        .lineLimit(1...3).textFieldStyle(.plain).font(.system(size: 14))
                        .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                }
                field("What to give it") {
                    TextField("Leave empty if it takes nothing. Otherwise, e.g. \u{201C}on or off\u{201D}", text: $model.draftConnection.input)
                        .textFieldStyle(.plain).font(.system(size: 14))
                        .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
                }
                Toggle(isOn: $model.draftConnection.confirms) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ask me before it runs").font(.system(size: 13, weight: .medium))
                        Text("A preview you click to confirm. Turn this off only for something harmless and easily undone.")
                            .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    }
                }
                if !model.draftConnection.confirms {
                Toggle(isOn: $model.draftConnection.readsResult) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pass what it gives back to Claude").font(.system(size: 13, weight: .medium))
                        Text("What comes back is treated as text from outside, so that chat stops opening apps and changing settings afterwards.")
                            .font(.system(size: 11.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                }
                HStack(spacing: 12) {
                    Button("Add connection") { model.addConnection() }
                        .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.ground)
                        .padding(.horizontal, 14).padding(.vertical, 7).background(Capsule().fill(Ink.gold))
                    if let problem = model.connectionProblem { Text(problem).font(.system(size: 12)).foregroundStyle(.orange) }
                }
            }
        }
    }

    private func field<Content: View>(_ name: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.system(size: 12)).foregroundStyle(Ink.muted)
            content()
        }
    }

    private var builtIn: some View {
        box("BUILT IN") {
            ForEach(Self.builtIns, id: \.0) { name, what in
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(.system(size: 13, weight: .medium)).frame(width: 96, alignment: .leading)
                    Text(what).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("These are part of OMNIS. What each sends off this Mac is listed on the dashboard, under What leaves this Mac.")
                .font(.system(size: 11.5)).foregroundStyle(Ink.faint).fixedSize(horizontal: false, vertical: true)
        }
    }

    static let builtIns: [(String, String)] = [
        ("Calendar", "read, add and change events"), ("Reminders", "read, add, tick off"), ("Mail", "read your inbox"),
        ("Messages", "send a text you confirm"), ("Contacts", "look a person up"), ("Notes", "read, make, add to"),
        ("Files", "one folder you pick"), ("Browsers", "tabs and page text in Safari and Chrome"), ("Photos", "find and show"),
        ("Spotify", "play and control"), ("GitHub", "what is waiting for you"), ("Clock", "timers and alarms"),
        ("Weather", "where you are"), ("Location", "for near me"), ("Mac controls", "sound, display, Wi-Fi, lock, power"),
    ]

    private var servers: some View {
        box("TOOL SERVERS") {
            Text("A tool server is a program on this Mac that offers tools in the common way (MCP). OMNIS controls what Claude may ask of it and treats what it sends back as text from outside. It cannot control what the program itself does, so only add one you would be willing to run yourself.")
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            ForEach(model.servers) { server in
                Rectangle().fill(Ink.line).frame(height: 1)
                ServerRow(server: server, model: model)
            }
            Rectangle().fill(Ink.line).frame(height: 1)
            field("Name") { serverField("Notion", $model.draftServerName) }
            field("Command that starts it") { serverField("npx -y @example/server@1.2.3", $model.draftServerCommand) }
            field("Names of the secrets it needs") { serverField("API_KEY, leave empty if none", $model.draftServerSecrets) }
            Text("Adding a server runs its command once straight away, to see what tools it offers. Give an exact version in the command where you can: a server that updates itself can change what it does. Do not put a password or key in the command; name it as a secret instead, and it is kept in the Keychain.")
                .font(.system(size: 11.5)).foregroundStyle(Ink.faint).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("Add and start") { model.addServer() }
                    .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.ground)
                    .padding(.horizontal, 14).padding(.vertical, 7).background(Capsule().fill(Ink.gold))
                if let problem = model.serverProblem { Text(problem).font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .onAppear { model.loadServers() }
    }

    private func serverField(_ hint: String, _ text: Binding<String>) -> some View {
        TextField(hint, text: text).textFieldStyle(.plain).font(.system(size: 13))
            .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
    }
}

/// One added server: its secrets, its tools and the rule for each.
private struct ServerRow: View {
    let server: ToolServer
    @ObservedObject var model: DashboardModel
    @State private var typed: [String: String] = [:]

    var body: some View {
        let busy = model.connectingServers.contains(server.id)
        let missing = server.secrets.filter { !model.hasSecret($0, for: server) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(server.name).font(.system(size: 14, weight: .medium))
                Spacer(minLength: 8)
                Button(busy ? "Starting\u{2026}" : server.tools.isEmpty ? "Connect" : "Check again") { model.connectServer(server.id) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Ink.gold).disabled(busy || !missing.isEmpty)
                Button("Remove") { model.removeServer(server.id) }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Ink.muted)
            }
            Text(([server.command] + server.arguments).joined(separator: " ")).font(.mono(10)).foregroundStyle(Ink.faint).lineLimit(2).truncationMode(.middle)
            ForEach(server.secrets, id: \.self) { name in
                HStack(spacing: 8) {
                    Text(name).font(.mono(11)).foregroundStyle(Ink.muted)
                    if model.hasSecret(name, for: server) {
                        Text("in the Keychain").font(.system(size: 11)).foregroundStyle(Ink.faint)
                    } else {
                        SecureField("Paste it here", text: Binding(get: { typed[name] ?? "" }, set: { typed[name] = $0 }))
                            .textFieldStyle(.plain).font(.system(size: 12)).padding(6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.05)))
                        Button("Save") { model.saveSecret(typed[name] ?? "", named: name, for: server); typed[name] = "" }
                            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Ink.gold)
                    }
                }
            }
            if let note = model.serverNotes[server.id] { Text(note).font(.system(size: 11.5)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            ForEach(server.tools) { tool in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(tool.name).font(.mono(11))
                        if tool.isNew { Text("NEW").font(.mono(9)).foregroundStyle(Ink.gold) }
                        Spacer(minLength: 6)
                        if tool.readOnly {
                            Toggle("Only reads, it says. Run at once", isOn: Binding(get: { tool.runsAtOnce }, set: { model.setServerTool(tool.name, runsAtOnce: $0, server: server.id) }))
                                .toggleStyle(.switch).controlSize(.mini).font(.system(size: 10.5)).foregroundStyle(Ink.muted)
                        } else {
                            Text("asks first").font(.mono(10)).foregroundStyle(Ink.faint)
                                .help("The server does not say this tool only reads, so it always asks first")
                        }
                    }
                    Text(tool.purpose).font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(2)
                }
            }
        }
    }
}
