import Foundation

/// The read-only subset of SFTP v3. OpenSSH owns the connection, host-key
/// checks and authentication. Filenames are length-prefixed bytes on stdin,
/// never shell commands, globs, or lines parsed from `sftp ls` output.
nonisolated final class SFTPConnection {
    struct Entry: Sendable {
        let name: String
        let isDirectory: Bool
    }

    private let ssh: Process
    private let input: FileHandle
    private let output: FileHandle
    private var sequence: UInt32 = 0
    private var root = ""
    private static let badPacket = URLError(.cannotParseResponse)
    private static let eof = UInt32(1)

    static func ssh(to host: String) throws -> Process {
        // Accept an OpenSSH config alias or user@host, not options or a URL.
        guard host.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]*(?:@[A-Za-z0-9_][A-Za-z0-9_.-]*)?\z"#,
                         options: .regularExpression) != nil else { throw URLError(.badURL) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-T", "-a", "-x", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                             "-oUpdateHostKeys=no", "-oClearAllForwardings=yes", "-oPermitLocalCommand=no",
                             "-oControlMaster=no", "-oControlPath=none", "-oConnectTimeout=10",
                             "-s", "--", host, "sftp"]
        return process
    }

    init(ssh: Process, folder: String) throws {
        self.ssh = ssh
        let send = Pipe(), receive = Pipe()
        input = send.fileHandleForWriting
        output = receive.fileHandleForReading
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        ssh.standardInput = send
        ssh.standardOutput = receive
        ssh.standardError = FileHandle.nullDevice
        try ssh.run()
        do {
            try withDeadline {
                try sendPacket(1, number(3)) // INIT
                var version = try receivePacket(type: 2)
                guard try version.word() == 3 else { throw Self.badPacket }
                // SFTP paths are not shell-expanded. A relative REALPATH
                // starts at the login directory; support the familiar ~/ form.
                let path = folder.hasPrefix("~/") ? String(folder.dropFirst(2)) : folder
                root = try canonical(path.isEmpty || path == "~" ? "." : path)
            }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        try? input.close()
        if ssh.isRunning { ssh.terminate() }
        try? output.close()
    }

    // Bound even a host that authenticates but never answers SFTP requests.
    private func withDeadline<T>(_ body: () throws -> T) throws -> T {
        let timeout = DispatchWorkItem { [ssh] in if ssh.isRunning { ssh.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
        defer { timeout.cancel() }
        return try body()
    }

    func list(_ components: [String]) throws -> [Entry] {
        try withDeadline {
            let path = try checkedPath(components)
            var opened = try request(11, field(path), reply: 102) // OPENDIR → HANDLE
            let handle = try field(opened.bytes())
            defer { try? closeHandle(handle) }
            var entries: [Entry] = []
            var count = 0
            while true {
                try Task.checkCancellation()
                do {
                    var page = try request(12, handle, reply: 104) // READDIR → NAME
                    let n = try Int(page.word())
                    count += n
                    guard n > 0, count <= 50_000 else { throw URLError(.dataLengthExceedsMaximum) }
                    for _ in 0..<n {
                        let name = try page.bytes()
                        _ = try page.bytes() // longname is for display, not parsing
                        let mode = try page.attributes().mode & 0o170000
                        if let name = String(data: name, encoding: .utf8), Self.validComponent(name),
                           mode == 0o040000 || mode == 0o100000 {
                            entries.append(Entry(name: name, isDirectory: mode == 0o040000))
                        }
                    }
                } catch Status.end { break }
            }
            return entries
        }
    }

    func read(_ components: [String], limit: Int) throws -> Data {
        try withDeadline {
            let path = try checkedPath(components)
            var opened = try request(3, field(path) + number(1) + number(0), reply: 102) // OPEN: READ only
            let handle = try field(opened.bytes())
            defer { try? closeHandle(handle) }
            var stat = try request(8, handle, reply: 105) // FSTAT
            let attrs = try stat.attributes()
            guard attrs.mode & 0o170000 == 0o100000 else { throw CocoaError(.fileReadNoPermission) }
            guard attrs.size <= UInt64(limit) else { throw URLError(.dataLengthExceedsMaximum) }
            var result = Data()
            while true {
                try Task.checkCancellation()
                do {
                    var chunk = try request(5, handle + number(0) + number(UInt32(result.count)) + number(65536), reply: 103)
                    let bytes = try chunk.bytes()
                    guard !bytes.isEmpty, bytes.count <= 65536 else { throw Self.badPacket }
                    guard result.count + bytes.count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                    result.append(bytes)
                } catch Status.end { return result }
            }
        }
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private func checkedPath(_ components: [String]) throws -> String {
        guard components.allSatisfy(Self.validComponent) else { throw CocoaError(.fileReadNoPermission) }
        let prefix = root == "/" ? "/" : root + "/"
        let requested = components.isEmpty ? root : prefix + components.joined(separator: "/")
        // Resolve on the server, not with Mac file URL APIs. Do not follow
        // symlinks (including links to a hidden file inside the root).
        guard try canonical(requested).utf8.elementsEqual(requested.utf8) else { throw CocoaError(.fileReadNoPermission) }
        return requested
    }

    private func canonical(_ path: String) throws -> String {
        var reply = try request(16, field(path), reply: 104) // REALPATH
        guard try reply.word() == 1, let name = try String(data: reply.bytes(), encoding: .utf8),
              name.hasPrefix("/"), !name.contains("\0") else { throw Self.badPacket }
        return name
    }

    private func closeHandle(_ handle: Data) throws { _ = try request(4, handle, reply: 101) }

    private enum Status: Error { case end }

    private func request(_ kind: UInt8, _ arguments: Data, reply: UInt8) throws -> Packet {
        sequence &+= 1
        try sendPacket(kind, number(sequence) + arguments)
        var packet = try receivePacket()
        let type = try packet.byte()
        guard try packet.word() == sequence else { throw Self.badPacket }
        if type == 101 { // STATUS
            switch try packet.word() {
            case 0 where reply == 101: return packet
            case Self.eof: throw Status.end
            case 2: throw CocoaError(.fileReadNoSuchFile)
            case 3: throw CocoaError(.fileReadNoPermission)
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        guard type == reply else { throw Self.badPacket }
        return packet
    }

    private func sendPacket(_ type: UInt8, _ data: Data) throws {
        try input.write(contentsOf: number(UInt32(data.count + 1)) + [type] + data)
    }

    private func receivePacket(type: UInt8? = nil) throws -> Packet {
        func readExactly(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                guard let bytes = try output.read(upToCount: count - data.count), !bytes.isEmpty else {
                    throw URLError(.networkConnectionLost)
                }
                data.append(bytes)
            }
            return data
        }
        var length = try Packet(readExactly(4))
        let size = try Int(length.word())
        guard (1...1_048_576).contains(size) else { throw Self.badPacket }
        var packet = try Packet(readExactly(size))
        if let type, try packet.byte() != type { throw Self.badPacket }
        return packet
    }

    private func number(_ n: UInt32) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
    private func field(_ data: Data) -> Data { number(UInt32(data.count)) + data }
    private func field(_ text: String) -> Data { field(Data(text.utf8)) }

    private struct Packet {
        var data: Data.SubSequence
        init(_ data: Data) { self.data = data[...] }
        mutating func take(_ n: Int) throws -> Data.SubSequence {
            guard n <= data.count else { throw SFTPConnection.badPacket }
            let part = data.prefix(n)
            data = data.dropFirst(n)
            return part
        }
        mutating func byte() throws -> UInt8 { try take(1).first! }
        mutating func word() throws -> UInt32 { try take(4).reduce(0) { $0 << 8 | UInt32($1) } }
        mutating func bytes() throws -> Data { let n = try Int(word()); return try Data(take(n)) }
        mutating func attributes() throws -> (size: UInt64, mode: UInt32) {
            let flags = try word()
            guard flags & ~0x8000_000F == 0 else { throw SFTPConnection.badPacket }
            let size = flags & 1 == 0 ? 0 : try UInt64(word()) << 32 | UInt64(word())
            if flags & 2 != 0 { _ = try take(8) }
            let mode = flags & 4 == 0 ? 0 : try word()
            if flags & 8 != 0 { _ = try take(8) }
            if flags & 0x8000_0000 != 0 {
                let count = try word()
                for _ in 0..<count { _ = try bytes(); _ = try bytes() }
            }
            return (size, mode)
        }
    }
}
