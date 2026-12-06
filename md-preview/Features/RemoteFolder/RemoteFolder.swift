import Foundation

/// One SSH session per remote window. Blocking pipe I/O runs on a dedicated
/// serial queue, not the main actor or the cooperative thread pool.
actor RemoteFolder {
    private nonisolated let queue = DispatchSerialQueue(label: "sh.pluk.md-preview.sftp")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    nonisolated let origin = URL(string: "md-remote://\(UUID().uuidString.lowercased())/")!
    nonisolated static let hiddenFoldersKey = "RemoteFolder.showHiddenFolders"
    private nonisolated let showsHiddenFolders: @Sendable () -> Bool
    private let host: String
    private let path: String
    private let makeSSH: @Sendable (String) throws -> Process
    private var connection: SFTPConnection?
    private var closed = false

    init(host: String, path: String,
         showsHiddenFolders: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: RemoteFolder.hiddenFoldersKey) },
         makeSSH: @escaping @Sendable (String) throws -> Process = SFTPConnection.ssh(to:)) {
        self.showsHiddenFolders = showsHiddenFolders
        self.host = host
        self.path = path
        self.makeSSH = makeSSH
    }

    func close() {
        closed = true
        connection?.close()
        connection = nil
    }

    /// A URL in the web view names a path *relative to the selected root*.
    /// It never becomes a file URL or contains the SSH host or credentials.
    nonisolated func components(of url: URL) throws -> [String] {
        guard url.scheme == origin.scheme, url.host == origin.host,
              url.user == nil, url.password == nil, url.port == nil else { throw URLError(.badURL) }
        let allowHidden = showsHiddenFolders()
        return try url.path(percentEncoded: true).split(separator: "/").map {
            guard let name = String($0).removingPercentEncoding, SFTPConnection.validComponent(name),
                  allowHidden || !name.hasPrefix(".") else {
                throw CocoaError(.fileReadNoPermission)
            }
            return name
        }
    }

    func list(_ url: URL) throws -> [SFTPConnection.Entry] {
        let parts = try components(of: url)
        let allowHidden = showsHiddenFolders()
        return try perform { try $0.list(parts) }.filter {
            if $0.name.hasPrefix(".") { return allowHidden && $0.isDirectory }
            return $0.isDirectory || ProjectFileIndex.markdownExtensions.contains(($0.name as NSString).pathExtension.lowercased())
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func read(_ url: URL, limit: Int) throws -> Data {
        let parts = try components(of: url)
        guard let file = parts.last, !file.hasPrefix(".") else { throw CocoaError(.fileReadNoPermission) }
        return try perform { try $0.read(parts, limit: limit) }
    }

    private func perform<T>(_ operation: (SFTPConnection) throws -> T) throws -> T {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        if connection == nil { connection = try SFTPConnection(ssh: makeSSH(host), folder: path) }
        do { return try operation(connection!) }
        catch {
            // After a failed request there may be a partial frame on the
            // pipe. The next explicit read/refresh gets a fresh session.
            connection?.close()
            connection = nil
            throw error
        }
    }
}
