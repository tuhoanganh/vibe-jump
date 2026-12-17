import SwiftUI

struct NewSessionPane: View {
    @ObservedObject var store: SessionStore
    @FocusState private var dirFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { store.closeNewSession() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
                Text("New session").themeFont(.headline)
                Spacer()
            }
            if let banner = store.banner {
                BannerView(text: banner, onDismiss: { store.banner = nil })
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            if store.reachableHosts.isEmpty {
                Text("No reachable Remote Machines. Refresh and try again.")
                    .themeFont(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Picker("Remote Machine", selection: $store.draft.host) {
                    ForEach(store.reachableHosts) { host in
                        Text(host.label).tag(host.key)
                    }
                }
                Picker("Type", selection: $store.draft.kind) {
                    ForEach(NewSessionKind.allCases) { kind in
                        Label(kind.title, systemImage: kind.symbol).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
                .help("\u{2318}1 Claude, \u{2318}2 SSH")
                if store.draft.kind.usesFolder {
                    folderRow
                } else {
                    Text("Opens a shell in the Remote Machine's home folder.")
                        .themeFont(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { store.closeNewSession() }
                Button {
                    store.submitNewSession()
                } label: {
                    if store.pendingAction == .newSession {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(store.draft.kind.actionTitle)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.draft.host.isEmpty || store.pendingAction != nil)
            }
        }
        .padding(14)
        .onAppear { focusFolder() }
        .onChange(of: store.draft.kind) { focusFolder() }
    }

    private var folderRow: some View {
        HStack(spacing: 6) {
            TextField("Folder", text: $store.draft.dir, prompt: Text("~ or ~/project or /abs/path"))
                .textFieldStyle(.roundedBorder)
                .focused($dirFocused)
            Menu {
                let suggestions = store.cwdSuggestions(for: store.draft.host)
                if suggestions.isEmpty {
                    Text("No folders in use on this Remote Machine")
                }
                ForEach(suggestions, id: \.self) { dir in
                    Button(dir) { store.draft.dir = dir }
                }
            } label: {
                Image(systemName: "folder")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Folders used by sessions on this Remote Machine")
        }
    }

    private func focusFolder() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { dirFocused = store.draft.kind.usesFolder }
    }
}
