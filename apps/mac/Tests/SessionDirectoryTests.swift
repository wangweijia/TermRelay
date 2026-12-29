import Foundation
import XCTest
@testable import TermRelay

final class SessionDirectoryTests: XCTestCase {
    func testListsDirectoryLevelsWithoutFollowingSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("workspace")
        let project = root.appendingPathComponent("projects/project")
        let outside = base.appendingPathComponent("outside")
        let files = FileManager.default
        try files.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: base) }
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        try files.createDirectory(at: root.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("readme.txt"))
        try files.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)

        XCTAssertEqual(try SessionDirectory.subdirectories(in: root, at: nil), ["projects"])
        XCTAssertEqual(try SessionDirectory.subdirectories(in: root, at: "projects"), ["project"])
        XCTAssertEqual(try SessionDirectory.subdirectories(in: root, at: "projects/project"), [])
        XCTAssertThrowsError(try SessionDirectory.subdirectories(in: root, at: "linked"))
        XCTAssertThrowsError(try SessionDirectory.subdirectories(in: root, at: "../outside"))
    }
}
