import Foundation
import XCTest
@testable import PopopxMacNode

/// Sprint 1 / F-01 / F-02: user-supplied paths must not reach the node's
/// protected store through a symlink, and the shredder must refuse a symlink
/// instead of overwriting its target.
final class PathContainmentTests: XCTestCase {
    // MARK: Harness

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppx-path-containment-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeEngines(in directory: URL) -> TenBusinessEngines {
        let settings = SettingsStore(fileURL: directory.appendingPathComponent("settings.json"))
        return TenBusinessEngines(
            settings: settings,
            hub: ConsoleEventHub(),
            ledgerDirectory: directory.appendingPathComponent("ledger", isDirectory: true)
        )
    }

    // MARK: Protected input resolution

    func testDirectPathInsideAProtectedRootIsDenied() throws {
        let base = makeDirectory()
        let root = base.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("secret.txt")
        try Data("top secret".utf8).write(to: file)

        XCTAssertTrue(TenBusinessEngines.isProtectedInput(root, protectedRoots: [root]))
        XCTAssertTrue(TenBusinessEngines.isProtectedInput(file, protectedRoots: [root]))
    }

    func testSymbolicLinkIntoAProtectedRootIsDenied() throws {
        let base = makeDirectory()
        let root = base.appendingPathComponent("sealed", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let secret = root.appendingPathComponent("key.bin")
        try Data("key material".utf8).write(to: secret)
        let link = base.appendingPathComponent("harmless.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)

        XCTAssertTrue(
            TenBusinessEngines.isProtectedInput(link, protectedRoots: [root]),
            "resolving the link must reveal the protected target"
        )
    }

    func testSymbolicLinkDirectoryAlongThePathIsDenied() throws {
        let base = makeDirectory()
        let root = base.appendingPathComponent("sandboxes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let victim = root.appendingPathComponent("inside.txt")
        try Data("sandboxed".utf8).write(to: victim)
        let hop = base.appendingPathComponent("hop", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: hop, withDestinationURL: root)

        XCTAssertTrue(
            TenBusinessEngines.isProtectedInput(hop.appendingPathComponent("inside.txt"), protectedRoots: [root]),
            "an intermediate symlinked directory must not launder the path"
        )
    }

    func testPlainFileOutsideTheProtectedRootsIsAllowed() throws {
        // Must-be-false control: the mechanism rejects by location, not by
        // rejecting every path.
        let base = makeDirectory()
        let root = base.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ordinary = base.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: ordinary)

        XCTAssertFalse(TenBusinessEngines.isProtectedInput(ordinary, protectedRoots: [root]))
    }

    func testSiblingWithTheRootsLiteralPrefixIsNotProtected() throws {
        // `vault2` shares the string prefix but is not inside `vault`; the
        // check must compare path components, not raw hasPrefix.
        let base = makeDirectory()
        let root = base.appendingPathComponent("vault", isDirectory: true)
        let sibling = base.appendingPathComponent("vault2", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let file = sibling.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: file)

        XCTAssertFalse(TenBusinessEngines.isProtectedInput(file, protectedRoots: [root]))
    }

    // MARK: Shredder

    func testShredRefusesASymbolicLinkAndLeavesTheTargetIntact() async throws {
        let base = makeDirectory()
        let target = base.appendingPathComponent("precious.txt")
        let original = Data("do not destroy me".utf8)
        try original.write(to: target)
        let link = base.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let engines = makeEngines(in: base)

        let shredded = await engines.shredSecurely(link)

        XCTAssertFalse(shredded, "a symlink must be refused, never followed")
        XCTAssertEqual(try Data(contentsOf: target), original, "the target's bytes must be untouched")
        var info = stat()
        XCTAssertEqual(target.path.withCString { lstat($0, &info) }, 0)
        XCTAssertEqual(try Data(contentsOf: link), original, "the link itself must survive the refusal")
    }

    func testShredOverwritesTheInodeThenUnlinksThePath() async throws {
        let base = makeDirectory()
        let file = base.appendingPathComponent("payload.bin")
        let original = Data((0 ..< 512 * 1024).map { UInt8($0 % 251) })
        try original.write(to: file)
        // A second hard link pins the same inode after the shredder unlinks
        // the path, so the overwrite itself is observable.
        let witness = base.appendingPathComponent("witness.bin")
        try FileManager.default.linkItem(at: file, to: witness)
        let engines = makeEngines(in: base)

        let shredded = await engines.shredSecurely(file)

        XCTAssertTrue(shredded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the path must be unlinked")
        let survived = try Data(contentsOf: witness)
        XCTAssertEqual(survived.count, original.count)
        XCTAssertNotEqual(survived, original, "the inode must have been overwritten before unlink")
    }

    func testShredRefusesANonRegularFileWithoutHanging() async throws {
        let base = makeDirectory()
        let fifo = base.appendingPathComponent("pipe")
        XCTAssertEqual(fifo.path.withCString { mkfifo($0, 0o600) }, 0)
        let engines = makeEngines(in: base)

        let shredded = await engines.shredSecurely(fifo)

        XCTAssertFalse(shredded, "a FIFO is not a regular file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fifo.path))
    }
}
