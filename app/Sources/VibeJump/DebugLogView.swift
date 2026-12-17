import SwiftUI

struct HookLogEntry: Identifiable {
    enum Outcome {
        case accepted(HookRequest)
        case rejected(HookRejection, method: String, path: String, at: Date)
    }

    let id = UUID()
    let outcome: Outcome

    var time: Date {
        switch outcome {
        case .accepted(let request): request.receivedAt
        case .rejected(_, _, _, let at): at
        }
    }

    var title: String {
        switch outcome {
        case .accepted(let request): request.event.kind.name
        case .rejected(let rejection, _, _, _): String(rejection.status)
        }
    }

    var session: String {
        if case .accepted(let request) = outcome { return String(request.event.sessionId.prefix(8)) }
        return ""
    }

    var source: String {
        if case .accepted(let request) = outcome { return request.source.label }
        return ""
    }

    var summary: String {
        let text: String
        switch outcome {
        case .accepted(let request): text = request.event.kind.summary
        case .rejected(let rejection, let method, let path, _): text = "\(method) \(path) \(rejection.reason)"
        }
        let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return oneLine.count > 160 ? String(oneLine.prefix(160)) + "…" : oneLine
    }

    var isRejected: Bool {
        if case .rejected = outcome { return true }
        return false
    }
}

@MainActor
final class HookEventLog: ObservableObject {
    static let capacity = 500

    @Published private(set) var entries: [HookLogEntry] = []
    @Published var serverState: HookServerState = .starting
    @Published var tunnels: [String: TunnelPhase] = [:]

    func record(_ request: HookRequest) {
        insert(HookLogEntry(outcome: .accepted(request)))
    }

    func record(rejection: HookRejection, method: String, path: String, at: Date = Date()) {
        insert(HookLogEntry(outcome: .rejected(rejection, method: method, path: path, at: at)))
    }

    func clear() { entries.removeAll() }

    private func insert(_ entry: HookLogEntry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }
}

struct EventLogView: View {
    @ObservedObject var log: HookEventLog

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let clockFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var headline: String {
        switch log.serverState {
        case .starting: "Starting hook server…"
        case .listening(let port): "Listening on 127.0.0.1:\(port)"
        case .failed(let message): "Hook server failed: \(message)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(headline).foregroundStyle(isFailed ? Color.red : Color.primary)
                Spacer()
                Text("\(log.entries.count) events").foregroundStyle(.secondary)
                Button("Clear") { log.clear() }
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(10)
            ForEach(log.tunnels.keys.sorted(), id: \.self) { host in
                if let phase = log.tunnels[host] {
                    let line = tunnelLine(host, phase)
                    Text(line.text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(line.failed ? Color.red : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            }
            Divider()
            if log.entries.isEmpty {
                Text("No events yet").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(log.entries) { row($0) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 320)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func tunnelLine(_ host: String, _ phase: TunnelPhase) -> (text: String, failed: Bool) {
        switch phase {
        case .connecting: ("tunnel \(host)  connecting", false)
        case .up(let port, _): ("tunnel \(host)  up, Remote Machine port \(port)", false)
        case .down(let reason, let retryAt, _):
            ("tunnel \(host)  down: \(reason), retry \(Self.clockFormat.string(from: retryAt))", true)
        }
    }

    private var isFailed: Bool {
        if case .failed = log.serverState { return true }
        return false
    }

    private func row(_ entry: HookLogEntry) -> some View {
        HStack(spacing: 10) {
            Text(Self.timeFormat.string(from: entry.time)).frame(width: 90, alignment: .leading).foregroundStyle(.secondary)
            Text(entry.title).frame(width: 136, alignment: .leading).foregroundStyle(entry.isRejected ? Color.red : Color.primary)
            Text(entry.session).frame(width: 64, alignment: .leading).foregroundStyle(.secondary)
            Text(entry.source).frame(width: 120, alignment: .leading).lineLimit(1).truncationMode(.middle)
            Text(entry.summary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 2)
    }
}
