import Foundation
import Security

struct HookServerConfig: Codable, Equatable, Sendable {
    let port: UInt16
    let token: String

    enum ConfigError: Error { case noFreePort, noRandomness, writeFailed(String) }

    static let fileName = "hook-server.json"

    static func loadOrCreate(in dir: URL) throws -> HookServerConfig {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent(fileName)
        if let data = try? Data(contentsOf: file) {
            if let config = try? JSONDecoder().decode(HookServerConfig.self, from: data), config.port != 0, !config.token.isEmpty {
                return config
            }
            AppLog.write("\(fileName) is unreadable, regenerating")
            try? FileManager.default.removeItem(at: file)
        }
        let config = HookServerConfig(port: try pickPort(), token: try makeToken())
        try write(config, to: file)
        return config
    }

    func replacingPort(in dir: URL) throws -> HookServerConfig {
        let next = HookServerConfig(port: try Self.pickPort(excluding: port), token: token)
        try HookInstaller.writeAtomically(try JSONEncoder().encode(next), to: dir.appendingPathComponent(Self.fileName), mode: 0o600)
        return next
    }

    private static func write(_ config: HookServerConfig, to file: URL) throws {
        let data = try JSONEncoder().encode(config)
        let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ConfigError.writeFailed(String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
    }

    private static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ConfigError.noRandomness }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func pickPort(excluding: UInt16? = nil) throws -> UInt16 {
        for _ in 0..<20 {
            let port = UInt16.random(in: 30000...39999)
            if port != excluding, canBind(port) { return port }
        }
        throw ConfigError.noFreePort
    }

    private static func canBind(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return result == 0
    }
}
