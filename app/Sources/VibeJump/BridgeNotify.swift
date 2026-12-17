import Foundation

/// A panel action the Remote Machine bot cannot observe, so the Local Machine tells it over ssh.
enum BridgeNotifyAction: Equatable, Sendable {
    case rename(String)
    case archive
    case unarchive
}

/// Returns at once; the Remote Machine is notified off the caller's thread.
protocol BridgeNotifying: Sendable {
    func notify(host: String, sessionId: String, action: BridgeNotifyAction)
}

/// The `--bridge-notify <host>` payload. `sessionId` comes first and it holds one clause, matching the engine's parser.
enum BridgeNotifyPayload {
    static func data(sessionId: String, action: BridgeNotifyAction) -> Data {
        let id = jsonString(sessionId)
        let body = switch action {
        case .rename(let name): "{\"sessionId\":\(id),\"rename\":\(jsonString(name))}"
        case .archive: "{\"sessionId\":\(id),\"archive\":true}"
        case .unarchive: "{\"sessionId\":\(id),\"unarchive\":true}"
        }
        return Data(body.utf8)
    }

    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}

struct EngineBridgeNotifier: BridgeNotifying {
    let engine: Engine
    let log: @Sendable (String) -> Void

    init(engine: Engine, log: @escaping @Sendable (String) -> Void = { AppLog.write($0) }) {
        self.engine = engine
        self.log = log
    }

    func notify(host: String, sessionId: String, action: BridgeNotifyAction) {
        let payload = BridgeNotifyPayload.data(sessionId: sessionId, action: action)
        let sid8 = String(sessionId.prefix(8))
        let engine = self.engine
        let log = self.log
        Task.detached(priority: .utility) {
            let result = await engine.bridgeNotify(host: host, payload: payload)
            guard result != "VJ_NOTIFY_OK" else { return }
            let reason = result.hasPrefix("VJ_NOTIFY_FAIL ")
                ? String(result.dropFirst("VJ_NOTIFY_FAIL ".count))
                : result
            log("tg notify fail \(host) \(sid8) \(reason)")
        }
    }
}
