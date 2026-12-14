import Darwin
import Foundation

struct StyledScreen: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        /// The cell's characters; empty for the right half of a wide character.
        var text: String
        var faint: Bool
    }

    struct Cursor: Equatable, Sendable {
        var x: Int
        /// The screen row, counted from the top of the visible screen.
        var row: Int
    }

    var rows: [[Cell]]
    var cursor: Cursor

    var lines: [String] { rows.map { $0.map(\.text).joined() } }
}

enum ITermAPIFailure: Error, Equatable, Sendable {
    /// No cookie: the Apple event's error number, or 0 for an unreadable reply or no iTerm2 at all.
    case cookie(Int)
    case connect(Int32)
    /// The WebSocket upgrade got this HTTP status instead of 101 (0 when the reply was unreadable).
    case handshake(Int)
    case io(Int32)
    case closed
    case malformed
    /// GetBufferResponse.status other than OK; 1 is SESSION_NOT_FOUND.
    case status(UInt64)
    case serverError

    var word: String {
        switch self {
        case .cookie(let code): "cookie=\(code)"
        case .connect(let errno): "connect=\(errno)"
        case .handshake(let status): "handshake=\(status)"
        case .io(let errno): "io=\(errno)"
        case .closed: "closed"
        case .malformed: "malformed"
        case .status(let status): "status=\(status)"
        case .serverError: "server-error"
        }
    }
}

/// What `request cookie and key for app named` returns. Neither word may reach a log.
struct ITermCookie: Sendable {
    let cookie: String
    let key: String

    init?(_ reply: String) {
        let words = reply.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard words.count == 2 else { return nil }
        cookie = String(words[0])
        key = String(words[1])
    }
}

enum Proto {
    enum Value {
        case varint(UInt64)
        case bytes(ArraySlice<UInt8>)
    }

    static func varint(_ value: UInt64) -> [UInt8] {
        var value = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }

    static func number(_ field: Int, _ value: UInt64) -> [UInt8] { varint(UInt64(field << 3)) + varint(value) }

    static func bytes(_ field: Int, _ payload: [UInt8]) -> [UInt8] {
        varint(UInt64(field << 3 | 2)) + varint(UInt64(payload.count)) + payload
    }

    /// Every field in order. Fixed-width fields are skipped; groups and truncation are malformed.
    static func fields(_ data: ArraySlice<UInt8>) throws -> [(Int, Value)] {
        var at = data.startIndex
        var out: [(Int, Value)] = []
        func readVarint() throws -> UInt64 {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while at < data.endIndex, shift < 64 {
                let byte = data[at]
                at += 1
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
            throw ITermAPIFailure.malformed
        }
        func skip(_ count: UInt64) throws {
            guard count <= UInt64(data.endIndex - at) else { throw ITermAPIFailure.malformed }
            at += Int(count)
        }
        while at < data.endIndex {
            let key = try readVarint()
            let field = Int(key >> 3)
            switch key & 7 {
            case 0: out.append((field, .varint(try readVarint())))
            case 1: try skip(8)
            case 2:
                let count = try readVarint()
                let start = at
                try skip(count)
                out.append((field, .bytes(data[start..<at])))
            case 5: try skip(4)
            default: throw ITermAPIFailure.malformed
            }
        }
        return out
    }
}

enum ITermBuffer {
    /// ClientOriginatedMessage{id 1, get_buffer_request 100{session 1, line_range 2{screen_contents_only 1},
    /// include_styles 3}}.
    static func request(session: String) -> [UInt8] {
        Proto.number(1, 1) + Proto.bytes(100, Proto.bytes(1, Array(session.utf8))
            + Proto.bytes(2, Proto.number(1, 1)) + Proto.number(3, 1))
    }

    private static let cellCap = 10_000

    /// ServerOriginatedMessage{error 2, get_buffer_response 100{status 1, contents 3, cursor 4{x 1, y 2},
    /// windowed_coord_range 6{coord_range 1{start 1{y 2}}}}}. The cursor's y counts from the top of the scrollback
    /// and the range's start is the first screen row's y; num_lines_above_screen was absent when measured. A row's
    /// cells come from LineContents{text 1, code_points_per_cell 2{num_code_points 1, repeats 2}, style 4{faint 10,
    /// repeats 22}}; a cell iTerm2 never wrote arrives as NUL, and cells right of the last write are not sent.
    static func screen(_ message: [UInt8]) -> Result<StyledScreen, ITermAPIFailure> {
        do {
            let top = try Proto.fields(message[...])
            if top.contains(where: { $0.0 == 2 }) { return .failure(.serverError) }
            guard let response = bytes(top, 100) else { return .failure(.malformed) }
            let fields = try Proto.fields(response)
            let status = number(fields, 1) ?? 0
            guard status == 0 else { return .failure(.status(status)) }
            let cursor = try embedded(fields, 4)
            let first = Int(truncatingIfNeeded: number(try embedded(embedded(embedded(fields, 6), 1), 1), 2) ?? 0)
            let rows = try fields.compactMap { field, value -> [StyledScreen.Cell]? in
                guard field == 3, case .bytes(let line) = value else { return nil }
                return try cells(line)
            }
            let x = Int(truncatingIfNeeded: number(cursor, 1) ?? 0)
            let y = Int(truncatingIfNeeded: number(cursor, 2) ?? 0)
            return .success(StyledScreen(rows: rows, cursor: StyledScreen.Cursor(x: x, row: y - first)))
        } catch {
            return .failure(.malformed)
        }
    }

    /// num_code_points counts UTF-16 units, measured: 👍 is 2 and the right half of a wide character is 0.
    private static func cells(_ line: ArraySlice<UInt8>) throws -> [StyledScreen.Cell] {
        let fields = try Proto.fields(line)
        let units = Array(String(decoding: bytes(fields, 1) ?? [], as: UTF8.self).utf16)
        var counts: [Int] = []
        var faint: [Bool] = []
        for (field, value) in fields {
            guard case .bytes(let run) = value, field == 2 || field == 4 else { continue }
            let inner = try Proto.fields(run)
            // Both repeats fields have no proto default, so a missing one is 0, as the iterm2 Python module reads it.
            let repeats = Int(clamping: number(inner, field == 2 ? 2 : 22) ?? 0)
            guard repeats <= cellCap - max(counts.count, faint.count) else { throw ITermAPIFailure.malformed }
            if field == 2 {
                counts += Array(repeating: Int(clamping: number(inner, 1) ?? 1), count: repeats)
            } else {
                faint += Array(repeating: (number(inner, 10) ?? 0) != 0, count: repeats)
            }
        }
        if counts.isEmpty { counts = Array(repeating: 1, count: units.count) }
        var at = 0
        let cells = try counts.enumerated().map { index, count in
            guard count <= units.count - at else { throw ITermAPIFailure.malformed }
            let cell = units[at..<at + count]
            at += count
            let text = cell.first == 0 ? " " : String(decoding: cell, as: UTF16.self)
            return StyledScreen.Cell(text: text, faint: index < faint.count && faint[index])
        }
        // Text no cell claims could be the owner's.
        guard at == units.count else { throw ITermAPIFailure.malformed }
        return cells
    }

    private static func embedded(_ fields: [(Int, Proto.Value)], _ field: Int) throws -> [(Int, Proto.Value)] {
        try bytes(fields, field).map { try Proto.fields($0) } ?? []
    }

    private static func bytes(_ fields: [(Int, Proto.Value)], _ field: Int) -> ArraySlice<UInt8>? {
        for (number, value) in fields where number == field { if case .bytes(let data) = value { return data } }
        return nil
    }

    private static func number(_ fields: [(Int, Proto.Value)], _ field: Int) -> UInt64? {
        for (number, value) in fields where number == field { if case .varint(let data) = value { return data } }
        return nil
    }
}

/// A WebSocket on iTerm2's unix socket, framed by hand: NWProtocolWebSocket on a unix endpoint failed with POSIX
/// error 53 (measured 2026-12-14 and 2026-12-15).
struct ITermAPISocket: Sendable {
    var path = NSHomeDirectory() + "/Library/Application Support/iTerm2/private/socket"
    /// One budget for the whole exchange, from connect to the reply's last byte.
    var timeout: TimeInterval = 1.5
    /// Shown in iTerm2's script console; the API needs some name.
    var advisoryName = "VibeJump"
    private static let messageCap = 8 << 20

    func exchange(_ request: [UInt8], cookie: ITermCookie) -> Result<[UInt8], ITermAPIFailure> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.connect(errno)) }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else { return .failure(.connect(errno)) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return .failure(.connect(ENAMETOOLONG)) }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let connectError = connected == 0 ? 0 : errno
        guard connectError == 0 || connectError == EINPROGRESS || connectError == EINTR else {
            return .failure(.connect(connectError))
        }
        var stream = Stream(fd: fd, deadline: DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1e9))
        do {
            if connectError != 0 {
                try stream.wait(POLLOUT)
                var pending: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &size)
                guard pending == 0 else { return .failure(.connect(pending)) }
            }
            try stream.write(Array(upgrade(cookie).utf8))
            let status = try stream.headerStatus()
            guard status == 101 else { return .failure(.handshake(status)) }
            try stream.write(Self.frame(request))
            return .success(try stream.message(cap: Self.messageCap))
        } catch let failure as ITermAPIFailure {
            return .failure(failure)
        } catch {
            return .failure(.malformed)
        }
    }

    private func upgrade(_ cookie: ITermCookie) -> String {
        var nonce = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&nonce, nonce.count)
        return [
            "GET / HTTP/1.1", "Host: localhost", "Upgrade: websocket", "Connection: Upgrade",
            "Sec-WebSocket-Key: \(Data(nonce).base64EncodedString())", "Sec-WebSocket-Version: 13",
            "Sec-WebSocket-Protocol: api.iterm2.com", "Origin: ws://localhost/",
            "x-iterm2-library-version: python 2.33", "x-iterm2-disable-auth-ui: true",
            "x-iterm2-cookie: \(cookie.cookie)", "x-iterm2-key: \(cookie.key)", "x-iterm2-advisory-name: \(advisoryName)",
        ].joined(separator: "\r\n") + "\r\n\r\n"
    }

    /// One masked binary frame, as RFC 6455 requires of a client.
    static func frame(_ payload: [UInt8]) -> [UInt8] {
        let count = payload.count
        var out: [UInt8] = [0x82]
        switch count {
        case ..<126: out.append(0x80 | UInt8(count))
        case ..<65536: out += [UInt8(0x80 | 126), UInt8(count >> 8), UInt8(count & 0xff)]
        default:
            out.append(UInt8(0x80 | 127))
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((count >> shift) & 0xff)) }
        }
        var mask = [UInt8](repeating: 0, count: 4)
        arc4random_buf(&mask, 4)
        return out + mask + payload.enumerated().map { $0.element ^ mask[$0.offset % 4] }
    }

    /// A non-blocking socket that polls before every read and write, so a server that dribbles bytes can't stretch
    /// the exchange past its one deadline.
    private struct Stream {
        let fd: Int32
        /// DispatchTime nanoseconds, which don't jump with the wall clock.
        let deadline: UInt64
        var buffer: [UInt8] = []

        func wait(_ events: Int32) throws {
            while true {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { throw ITermAPIFailure.io(ETIMEDOUT) }
                var watch = pollfd(fd: fd, events: Int16(events), revents: 0)
                let ready = poll(&watch, 1, Int32(clamping: (deadline - now + 999_999) / 1_000_000))
                if ready > 0 { return }
                if ready < 0, errno != EINTR { throw ITermAPIFailure.io(errno) }
            }
        }

        func write(_ bytes: [UInt8]) throws {
            var sent = 0
            while sent < bytes.count {
                try wait(POLLOUT)
                let count = bytes[sent...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    sent += count
                    continue
                }
                let code = count == 0 ? EPIPE : errno
                guard code == EINTR || code == EAGAIN else { throw ITermAPIFailure.io(code) }
            }
        }

        mutating func fill() throws {
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                try wait(POLLIN)
                let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if count > 0 {
                    buffer += chunk[..<count]
                    return
                }
                guard count < 0 else { throw ITermAPIFailure.closed }
                let code = errno
                guard code == EINTR || code == EAGAIN else { throw ITermAPIFailure.io(code) }
            }
        }

        mutating func take(_ count: Int) throws -> [UInt8] {
            while buffer.count < count { try fill() }
            defer { buffer.removeFirst(count) }
            return Array(buffer[..<count])
        }

        mutating func headerStatus() throws -> Int {
            let end: [UInt8] = Array("\r\n\r\n".utf8)
            while true {
                if let range = buffer.firstRange(of: end) {
                    let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    buffer.removeFirst(range.upperBound)
                    let words = head.prefix { $0 != "\r" }.split(separator: " ")
                    return words.count > 1 ? Int(words[1]) ?? 0 : 0
                }
                guard buffer.count < 16384 else { return 0 }
                try fill()
            }
        }

        mutating func message(cap: Int) throws -> [UInt8] {
            var message: [UInt8] = []
            while true {
                let head = try take(2)
                var length = Int(head[1] & 0x7f)
                if length == 126 {
                    length = try take(2).reduce(0) { $0 << 8 | Int($1) }
                } else if length == 127 {
                    let wide = try take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    guard wide <= UInt64(cap) else { throw ITermAPIFailure.malformed }
                    length = Int(wide)
                }
                guard message.count + length <= cap else { throw ITermAPIFailure.malformed }
                let mask = head[1] & 0x80 != 0 ? try take(4) : nil
                var payload = try take(length)
                if let mask { payload = payload.enumerated().map { $0.element ^ mask[$0.offset % 4] } }
                switch head[0] & 0x0f {
                case 0x8: throw ITermAPIFailure.closed
                case 0x9, 0xa: continue
                default:
                    message += payload
                    if head[0] & 0x80 != 0 { return message }
                }
            }
        }
    }
}
