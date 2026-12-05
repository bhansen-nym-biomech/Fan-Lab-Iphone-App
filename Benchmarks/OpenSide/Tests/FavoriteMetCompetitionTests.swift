import Foundation
import XCTest

final class FavoriteMetCompetitionTests: XCTestCase {
    @MainActor
    func testBoardIDSeparatesSourcesSidesAndAmbiguousStrings() {
        let id = FavoriteMetCompetition.boardID(referenceID: "Lindor-L", versionID: "whole-v1")
        XCTAssertEqual(id, FavoriteMetCompetition.boardID(referenceID: "Lindor-L", versionID: "whole-v1"))
        XCTAssertNotEqual(id, FavoriteMetCompetition.boardID(referenceID: "Lindor-R", versionID: "whole-v1"))
        XCTAssertNotEqual(id, FavoriteMetCompetition.boardID(referenceID: "Lindor-L", versionID: "whole-v1|film-room"))
        XCTAssertNotEqual(FavoriteMetCompetition.boardID(referenceID: "c", versionID: "ab"),
                          FavoriteMetCompetition.boardID(referenceID: "bc", versionID: "a"))
    }

    func testOfflineRetryPreservesNewerPersonalBestAndOtherPlayersAcrossRelaunch() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("pending.json")
        let fan = UUID(), secondFan = UUID()
        func score(_ participant: UUID, _ score: Double) -> CompetitionSubmission {
            CompetitionSubmission(boardID: "board", participantID: participant, nickname: "Fan", score: score)
        }
        var queue = try CompetitionOutbox(file: file)
        let old = score(fan, 0.83), improved = score(fan, 0.92), other = score(secondFan, 0.86)
        try queue.enqueue(old)
        try queue.enqueue(other)
        try queue.enqueue(improved)
        try queue.enqueue(old)
        try queue.acknowledge(old)
        var restored = try CompetitionOutbox(file: file)
        XCTAssertEqual(restored.pending, [improved, other])
        try restored.acknowledge(improved)
        try restored.acknowledge(improved)
        XCTAssertEqual(try CompetitionOutbox(file: file).pending, [other])
        try restored.clear()
        XCTAssertEqual(try CompetitionOutbox(file: file).pending, [])
    }
}
