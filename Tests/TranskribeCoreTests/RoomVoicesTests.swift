import Foundation
import Testing
@testable import TranskribeCore

/// Voices made of numbers, as alike as real ones through one laptop microphone: two samples of the
/// same person match at about 0.5, of two people at about 0.25.
@Suite struct RoomVoicesTests {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state ^ (state >> 31) }
    }

    /// `script`: who talks, for how many samples.
    private func samples(_ script: [(person: Int, count: Int)], seed: UInt64 = 7) -> [RoomVoices.Sample] {
        var random = Generator(state: seed)
        func noise() -> [Float] { Voiceprint.normalized((0..<256).map { _ in Float.random(in: -1...1, using: &random) }) }
        let room = noise(), people = (0..<4).map { _ in noise() }
        var result: [RoomVoices.Sample] = []
        for turn in script {
            for _ in 0..<turn.count {
                let own = noise()
                let mixed = (0..<256).map { 0.5 * room[$0] + 0.5 * people[turn.person][$0] + 0.7 * own[$0] }
                result.append(.init(start: Double(result.count) * RoomVoices.hop, voiceprint: Voiceprint.normalized(mixed)))
            }
        }
        return result
    }

    @Test func hearsTheSecondPersonTakeOver() {
        let voices = RoomVoices.voices(of: samples([(0, 10), (1, 8)]))
        #expect(voices == Array(repeating: voices[0], count: 10) + Array(repeating: voices[17], count: 8))
        #expect(voices[0] != voices[17])
    }

    @Test func knowsSomeoneWhoComesBack() {
        let voices = RoomVoices.voices(of: samples([(0, 8), (1, 6), (0, 7), (2, 8), (1, 6)]))
        #expect(Set(voices).count == 3)
        #expect(voices[2] == voices[16])
        #expect(voices[10] == voices[32])
    }

    @Test func onePersonStaysOnePerson() {
        for seed in 1...5 { #expect(Set(RoomVoices.voices(of: samples([(0, 80)], seed: UInt64(seed)))).count == 1) }
    }

    @Test func aCoughIsNotAPerson() {
        #expect(Set(RoomVoices.voices(of: samples([(0, 20), (1, 2), (0, 20)]))).count == 1)
    }

    @Test func honorsAKnownNumberOfPeople() {
        let talk = samples([(0, 10), (1, 8), (2, 8)])
        #expect(Set(RoomVoices.voices(of: talk, count: 2)).count == 2)
        #expect(Set(RoomVoices.voices(of: talk, count: 1)).count == 1)
    }

    @Test func turnsChangeOverInThePause() {
        let turns = RoomVoices.turns(of: samples([(0, 10), (1, 8)])) { from, to in
            #expect(from < 7.6 && 7.4 < to)
            return 7.5
        }
        #expect(turns.map(\.speaker) == [1, 2])
        #expect(turns[0].end == 7.5 && turns[1].start == 7.5)
    }

    @Test func nothingHeardIsNobody() {
        #expect(RoomVoices.turns(of: []) { from, _ in from }.isEmpty)
    }
}
