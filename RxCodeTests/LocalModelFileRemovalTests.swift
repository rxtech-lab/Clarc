import Foundation
import XCTest
@testable import RxCode

final class LocalModelFileRemovalTests: XCTestCase {
    func testRemovingVariantsCleansUnindexedFilesAndPreservesResumableDownloads() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let repo = root.appending(path: "owner__model")
        defer { try? fm.removeItem(at: root) }
        let files = ["first.gguf", "second.gguf", "encoder.gguf", "vae.safetensors",
                     "transformer/0.safetensors", ".downloads/orphan/weights.partial", ".downloads/transfer/weights.partial"]
        for name in files {
            let file = repo.appending(path: name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }

        try LocalModelFileRemoval.remove(directory: repo, in: root, files: ["first.gguf", "encoder.gguf"],
                                         siblingFiles: ["second.gguf", "encoder.gguf"], hasSiblings: true)
        XCTAssertFalse(fm.fileExists(atPath: repo.appending(path: "first.gguf").path))
        for name in files.dropFirst() {
            XCTAssertTrue(fm.fileExists(atPath: repo.appending(path: name).path), name)
        }

        try LocalModelFileRemoval.remove(directory: repo, in: root, files: ["second.gguf"],
                                         siblingFiles: [], hasSiblings: false, resumableTransfers: ["transfer"])
        XCTAssertFalse(fm.fileExists(atPath: repo.appending(path: ".downloads/orphan").path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: repo.path), [".downloads"])
        XCTAssertTrue(fm.fileExists(atPath: repo.appending(path: ".downloads/transfer/weights.partial").path))
        try fm.removeItem(at: repo.appending(path: ".downloads/transfer"))
        try LocalModelFileRemoval.remove(directory: repo, in: root, files: [], siblingFiles: [], hasSiblings: false)
        XCTAssertFalse(fm.fileExists(atPath: repo.path))
        try LocalModelFileRemoval.remove(directory: repo, in: root, files: [], siblingFiles: [], hasSiblings: false)
    }

    func testCleanupFailureKeepsPrimaryWeightForRetry() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let repo = root.appending(path: "owner__model")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)
        let weight = repo.appending(path: "model.gguf")
        try Data([1]).write(to: weight)
        XCTAssertThrowsError(try LocalModelFileRemoval.remove(
            directory: repo, in: root, files: ["model.gguf", "z/../invalid"],
            siblingFiles: [], hasSiblings: true, primaryFile: "model.gguf"
        ))
        XCTAssertTrue(fm.fileExists(atPath: weight.path))
    }

    func testRejectsDirectoryOutsideModelStorage() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        XCTAssertThrowsError(try LocalModelFileRemoval.remove(directory: root, in: root, files: [],
                                                              siblingFiles: [], hasSiblings: false))
    }
}
