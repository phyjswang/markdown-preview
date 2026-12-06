import Foundation
import XCTest
@testable import MarkdownHelpers

final class RemoteFolderTests: XCTestCase {
    func testHostIsAnOpenSSHArgumentNotAnOptionOrCommand() throws {
        XCTAssertThrowsError(try SFTPConnection.ssh(to: "-F"))
        XCTAssertThrowsError(try SFTPConnection.ssh(to: "host\nother"))
        let ssh = try SFTPConnection.ssh(to: "reader@host-alias")
        XCTAssertEqual(Array((ssh.arguments ?? []).suffix(3)), ["--", "reader@host-alias", "sftp"])
        XCTAssertTrue(ssh.arguments?.contains("-oStrictHostKeyChecking=yes") == true)
    }

    func testURLPathsAreBoundToOneFolderAndDecodedOnce() throws {
        let folder = RemoteFolder(host: "docs", path: "~/notes", showsHiddenFolders: { false })
        let root = folder.origin.absoluteString
        for path in ["%2e%2e/secrets.md", "dir%2Ffile.md", ".ssh/config", "%00.md"] {
            XCTAssertThrowsError(try folder.components(of: XCTUnwrap(URL(string: root + path))))
        }
        XCTAssertThrowsError(try folder.components(of: URL(fileURLWithPath: "/tmp/local.md")))
        XCTAssertThrowsError(try folder.components(of: XCTUnwrap(URL(string: "md-remote://other/doc.md"))))
        XCTAssertEqual(try folder.components(of: XCTUnwrap(URL(string: root + "dir/a%20%252F.md#heading"))),
                       ["dir", "a %2F.md"])
    }

    /// Exercise real v3 packets without a network, credentials or a running sshd.
    func testBrowseAndReadAgainstReadOnlySFTPSubsystem() async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let name = "Résumé #1 [draft].md"
        let data = Data(repeating: 65, count: 131_073) // multiple READ replies
        try data.write(to: temp.appending(component: name))
        try Data().write(to: temp.appending(path: ".hidden.md"))
        try Data().write(to: temp.appending(path: "other.txt"))
        try FileManager.default.createSymbolicLink(atPath: temp.appending(path: "linked.md").path,
                                                   withDestinationPath: ".hidden.md")
        let hidden = temp.appending(path: ".notes")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try data.write(to: hidden.appending(path: "plan.md"))
        let makeSSH: @Sendable (String) throws -> Process = { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
            process.arguments = ["-R"]
            return process
        }
        let folder = RemoteFolder(host: "fixture", path: temp.path, showsHiddenFolders: { false }, makeSSH: makeSSH)
        do {
            let entries = try await folder.list(folder.origin)
            XCTAssertEqual(entries.map(\.name), [name])
            let file = folder.origin.appending(component: name)
            let received = try await folder.read(file, limit: data.count)
            XCTAssertEqual(received, data)
            do { _ = try await folder.read(file, limit: 100); XCTFail("Oversized file opened") }
            catch let e as URLError { XCTAssertEqual(e.code, .dataLengthExceedsMaximum) }
            do { _ = try await folder.read(folder.origin.appending(path: "linked.md"), limit: 100); XCTFail("Followed symlink") }
            catch let e as CocoaError { XCTAssertEqual(e.code, .fileReadNoPermission) }
        } catch { await folder.close(); throw error }
        await folder.close()

        let shown = RemoteFolder(host: "fixture", path: temp.path, showsHiddenFolders: { true }, makeSSH: makeSSH)
        do {
            let entries = try await shown.list(shown.origin)
            XCTAssertEqual(entries.map(\.name), [".notes", name])
            let page = try await shown.read(shown.origin.appending(path: ".notes/plan.md"), limit: data.count)
            XCTAssertEqual(page, data)
            for path in [".hidden.md", "linked.md", "%2e%2e/plan.md", "%2e/plan.md"] {
                let url = try XCTUnwrap(URL(string: shown.origin.absoluteString + path))
                do { _ = try await shown.read(url, limit: data.count); XCTFail("Opened " + path) }
                catch let e as CocoaError { XCTAssertEqual(e.code, .fileReadNoPermission) }
            }
        } catch { await shown.close(); throw error }
        await shown.close()
    }
}
