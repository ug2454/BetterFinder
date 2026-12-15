import Foundation
import XCTest
@testable import DirectoryCore

final class FileActionsTests: XCTestCase {
    func testCreateRenameAndCopyPreserveContentsAndRejectCollisions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let folder = try FileActions.createFolder(in: root, name: "New Folder")
        XCTAssertThrowsError(try FileActions.createFolder(in: root, name: "New Folder"))
        let source = root.appendingPathComponent("original.txt")
        try Data("keep me".utf8).write(to: source)
        let renamed = try FileActions.rename(source, to: "résumé.txt")
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        let copy = try FileActions.copy(renamed, into: folder)
        XCTAssertEqual(try Data(contentsOf: copy), Data("keep me".utf8))
        XCTAssertTrue(fm.fileExists(atPath: renamed.path))
        let duplicate = try FileActions.copy(renamed, into: folder)
        XCTAssertEqual(duplicate.lastPathComponent, "résumé copy.txt")
        XCTAssertEqual(try Data(contentsOf: duplicate), Data("keep me".utf8))
        XCTAssertEqual(try Data(contentsOf: copy), Data("keep me".utf8))
        try Data("other".utf8).write(to: source)
        XCTAssertThrowsError(try FileActions.rename(renamed, to: "original.txt"))
        XCTAssertEqual(try Data(contentsOf: source), Data("other".utf8))
    }

    func testPasteInSameFolderUsesNextAvailableCopyName() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        for name in ["report.txt", "README", ".hidden"] {
            let source = root.appendingPathComponent(name)
            try Data("original".utf8).write(to: source)
            let stem = source.pathExtension.isEmpty ? name : source.deletingPathExtension().lastPathComponent
            let ext = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
            let first = try FileActions.copy(source, into: root)
            XCTAssertEqual(first.lastPathComponent, stem + " copy" + ext)
            try Data("preserve duplicate".utf8).write(to: first)
            let second = try FileActions.copy(source, into: root)
            XCTAssertEqual(second.lastPathComponent, stem + " copy 2" + ext)
            XCTAssertEqual(try Data(contentsOf: second), Data("original".utf8))
            XCTAssertEqual(try Data(contentsOf: first), Data("preserve duplicate".utf8))
        }
        let folder = try FileActions.createFolder(in: root, name: "Folder.with.dots")
        try Data("nested".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let duplicate = try FileActions.copy(folder, into: root)
        XCTAssertEqual(duplicate.lastPathComponent, "Folder.with.dots copy")
        XCTAssertEqual(try Data(contentsOf: duplicate.appendingPathComponent("child.txt")), Data("nested".utf8))
    }

    func testInvalidNamesAndRecursiveCopiesAreRejected() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        for name in ["", " ", ".", "..", "../escape", "a/b", "a:b", "a\n"] {
            XCTAssertThrowsError(try FileActions.createFolder(in: root, name: name))
        }
        let child = try FileActions.createFolder(in: root, name: "child")
        XCTAssertThrowsError(try FileActions.copy(root, into: child))
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: child)
        XCTAssertThrowsError(try FileActions.copy(root, into: link))
        let dangling = root.appendingPathComponent("dangling")
        try fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: root.appendingPathComponent("missing").path)
        XCTAssertThrowsError(try FileActions.createFolder(in: root, name: "dangling"))
    }

    func testZipFolderPreservesHierarchyAndContents() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let folder = try FileActions.createFolder(in: root, name: "TestFolder")
        let subfolder = try FileActions.createFolder(in: folder, name: "Sub")
        let file1 = folder.appendingPathComponent("hello.txt")
        let file2 = subfolder.appendingPathComponent("nested.txt")
        try Data("hello world".utf8).write(to: file1)
        try Data("nested data".utf8).write(to: file2)

        let zipURL = try FileActions.zip(folder, into: root)
        XCTAssertEqual(zipURL.lastPathComponent, "TestFolder.zip")
        XCTAssertTrue(fm.fileExists(atPath: zipURL.path))

        // Verify unzipping restores contents
        let unpackDir = root.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, unpackDir.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let unpackedFile1 = unpackDir.appendingPathComponent("TestFolder/hello.txt")
        let unpackedFile2 = unpackDir.appendingPathComponent("TestFolder/Sub/nested.txt")
        XCTAssertEqual(try Data(contentsOf: unpackedFile1), Data("hello world".utf8))
        XCTAssertEqual(try Data(contentsOf: unpackedFile2), Data("nested data".utf8))
    }

    func testZipCollisionGeneratesNumberedArchive() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let folder = try FileActions.createFolder(in: root, name: "Photos")
        try Data("img".utf8).write(to: folder.appendingPathComponent("pic.png"))

        let first = try FileActions.zip(folder, into: root)
        XCTAssertEqual(first.lastPathComponent, "Photos.zip")

        let second = try FileActions.zip(folder, into: root)
        XCTAssertEqual(second.lastPathComponent, "Photos 2.zip")

        let third = try FileActions.zip(folder, into: root)
        XCTAssertEqual(third.lastPathComponent, "Photos 3.zip")
    }

    func testZipMultipleFoldersIntoSingleArchive() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let folder1 = try FileActions.createFolder(in: root, name: "FolderA")
        try Data("fileA".utf8).write(to: folder1.appendingPathComponent("a.txt"))
        let folder2 = try FileActions.createFolder(in: root, name: "FolderB")
        try Data("fileB".utf8).write(to: folder2.appendingPathComponent("b.txt"))

        let archiveURL = try FileActions.zip([folder1, folder2], into: root)
        XCTAssertEqual(archiveURL.lastPathComponent, "Archive.zip")
        XCTAssertTrue(fm.fileExists(atPath: archiveURL.path))

        // Verify unzipping
        let unpackDir = root.appendingPathComponent("unpacked")
        try fm.createDirectory(at: unpackDir, withIntermediateDirectories: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archiveURL.path, unpackDir.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        XCTAssertTrue(fm.fileExists(atPath: unpackDir.appendingPathComponent("FolderA/a.txt").path))
        XCTAssertTrue(fm.fileExists(atPath: unpackDir.appendingPathComponent("FolderB/b.txt").path))
    }

    func testZipNonExistentSourceFails() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nonexistent = root.appendingPathComponent("does_not_exist")
        XCTAssertThrowsError(try FileActions.zip(nonexistent, into: root))
    }
}
