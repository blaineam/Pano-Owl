import Testing
import Foundation
@testable import Pano_Owl

/// "Open from Files" folder expansion: a picked folder becomes its image files in a
/// stable order; a picked file passes straight through.
struct LibraryFolderTests {

    static func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("Library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test("A folder expands to its image files, sorted by name, any extension case")
    func folderExpansion() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["c.JPG", "a.heic", "b.png", "d.tiff", "e.HEIF", "f.jpeg", "g.tif",
                     "notes.txt", "clip.mov", "raw.dng", "noext"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        let names = LibraryView.imageFiles(in: dir).map(\.lastPathComponent)
        #expect(names == ["a.heic", "b.png", "c.JPG", "d.tiff", "e.HEIF", "f.jpeg", "g.tif"])
    }

    @Test("Sub-folders are not descended into, even when named like an image")
    func noRecursion() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("top.jpg"))
        let sub = dir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: sub.appendingPathComponent("inner.jpg"))
        let names = LibraryView.imageFiles(in: dir).map(\.lastPathComponent)
        #expect(names == ["top.jpg"])
    }

    @Test("A single file passes through untouched (whatever its type); a missing path yields nothing")
    func singleFileAndMissing() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("pano.png")
        try Data("x".utf8).write(to: file)
        #expect(LibraryView.imageFiles(in: file) == [file])
        #expect(LibraryView.imageFiles(in: dir.appendingPathComponent("gone")).isEmpty)
    }

    @Test("An empty folder yields nothing")
    func emptyFolder() throws {
        let dir = try Self.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(LibraryView.imageFiles(in: dir).isEmpty)
    }
}
