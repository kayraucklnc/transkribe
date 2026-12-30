import Foundation
import Testing
@testable import TranskribeCore

@Suite struct SpeakerContinuityTests {
    private func turn(_ start: Double, _ end: Double, _ speaker: Int) -> SpeakerTurn { SpeakerTurn(start: start, end: end, speaker: speaker) }

    @Test func keepsNumbersWhenTheGroupingReordersThem() {
        let old = [turn(0, 5, 1), turn(5, 10, 2)]
        let new = [turn(0, 5, 2), turn(5, 10, 1), turn(10, 14, 2)]
        #expect(SpeakerContinuity.align(new, to: old) == [turn(0, 5, 1), turn(5, 10, 2), turn(10, 14, 1)])
    }

    @Test func someoneNewGetsANewNumber() {
        let old = [turn(0, 5, 1), turn(5, 10, 2)]
        let new = [turn(0, 5, 1), turn(5, 10, 2), turn(10, 14, 3)]
        #expect(SpeakerContinuity.align(new, to: old).map(\.speaker) == [1, 2, 3])
        // A voice split off from an earlier one: the part that shares most keeps the number.
        #expect(SpeakerContinuity.align([turn(0, 1, 7), turn(1, 5, 8)], to: [turn(0, 5, 1)]).map(\.speaker) == [2, 1])
    }

    @Test func newTurnsSpeakAsTheVoiceTheirSlotHeldLast() {
        // Slot 4 was voice 1, then voice 2.
        let settled = [turn(0, 5, 1), turn(5, 10, 2)]
        let raw = [turn(0, 5, 4), turn(5, 10, 4), turn(10, 13, 4)]
        #expect(SpeakerContinuity.extend(settled, until: 10, with: raw) == settled + [turn(10, 13, 2)])
        #expect(SpeakerContinuity.extend(settled, until: 13, with: raw) == settled)
    }

    @Test func windowsOfAGrowingTurnStayPut() {
        let short = VoiceSeparator.windows(for: [turn(0, 10, 1)], isGrowing: true)
        let long = VoiceSeparator.windows(for: [turn(0, 21, 1)], isGrowing: true)
        #expect(short.dropLast().allSatisfy { long.contains($0) })
        #expect(long.last?.end == 21)
    }
}
