import Foundation
import TranskribeCore

extension AppModel {
    func retry(_ id: Transcript.ID) {
        guard case .failed = transcript(id)?.status else { return }
        update(id, persist: true) { $0.status = .pending }
        processQueue()
    }

    /// Throws away the transcript text and runs the whole pipeline again.
    func transcribeAgain(_ id: Transcript.ID) {
        guard let transcript = transcript(id), transcript.hasAudio, transcript.status != .transcribing, transcribingID != id else { return }
        store.clearCheckpoints(for: transcript)
        update(id, persist: true) {
            $0.status = .pending
            $0.segments = []
        }
        processQueue()
    }

    /// Re-runs speaker detection with a known number of speakers (nil = automatic).
    func setSpeakerCount(_ count: Int?, for id: Transcript.ID) {
        guard let transcript = transcript(id), transcript.hasAudio, transcript.status == .done, activity[id] == nil else { return }
        activity[id] = .identifyingSpeakers
        Task {
            defer { activity[id] = nil }
            do {
                let segments = try await relabelSpeakers(in: transcript, speakerCount: count)
                update(id, persist: true) {
                    $0.segments = segments
                    $0.speakerNames = $0.speakerNames.filter { $0.key == SpeakerID.me }
                    // Numbers changed, so links to people no longer point at the right voices.
                    $0.speakerPeople = $0.speakerPeople.filter { $0.key == SpeakerID.me }
                    $0.speakerVoiceprints = [:]
                    if $0.meSpeaker != SpeakerID.me { $0.meSpeaker = nil }
                }
                // Known people are found again by their voice.
                await learnVoices(of: id, recognize: true)
            } catch {
                show(message: "Couldn't identify speakers. \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Queue

    func preloadModel() {
        Task {
            do {
                try await engine.prepare(onProgress: { [weak self] in self?.reportPreparation($0) })
            } catch {
                modelPreparation = nil
            }
        }
    }

    /// Transcribes pending items one at a time, oldest first.
    func processQueue() {
        guard queueTask == nil else { return }
        queueTask = Task {
            while !Task.isCancelled, let next = transcripts.last(where: { $0.status == .pending }) {
                transcribingID = next.id
                await transcribe(next)
                transcribingID = nil
            }
            if !Task.isCancelled { queueTask = nil }
        }
    }

    private func transcribe(_ transcript: Transcript) async {
        let id = transcript.id
        update(id, persist: false) { $0.status = .transcribing }
        activity[id] = .transcribing(0)
        activityStarted[id] = Date()
        defer { activity[id] = nil; activityStarted[id] = nil }
        do {
            try await engine.prepare(onProgress: { [weak self] in self?.reportPreparation($0) })
            // A recording cut off by a force quit or crash is rebuilt from its live copy.
            var repaired = false
            for track in transcript.tracks {
                repaired = try await TrackRepair.repairIfNeeded(store.audioURL(for: transcript, track: track)) || repaired
            }
            if repaired || transcript.duration == 0 {
                let length = await duration(of: transcript)
                update(id, persist: true) { $0.duration = length }
            }
            let sources = transcript.tracks.map { track in
                (track, FileAudioSource(url: store.audioURL(for: transcript, track: track)) as AudioSource)
            }
            try await runPipeline(for: transcript, sources: sources, isLive: false)
        } catch is CancellationError {
            update(id, persist: true) { $0.status = .pending }
        } catch {
            update(id, persist: true) { $0.status = .failed(error.localizedDescription) }
            if case .ready = modelPreparation {} else { modelPreparation = nil }
        }
    }

    // MARK: - Pipeline

    /// Transcribes every track (all of them together), shows results as they come, saves
    /// checkpoints, and finishes with speaker labels and a merged transcript.
    func runPipeline(for transcript: Transcript, sources: [(AudioTrack, AudioSource)], isLive: Bool) async throws {
        let engine = self.engine
        let id = transcript.id
        let startedAt: Date
        if case .recording(let since) = recordingState { startedAt = since } else { startedAt = transcript.createdAt }
        let progress = PipelineProgress(trackCount: sources.count, startedAt: startedAt)

        let results = try await withThrowingTaskGroup(of: (Int, TrackTranscriber.Result).self) { group in
            for (index, (track, source)) in sources.enumerated() {
                let report: @Sendable (LiveTrackProgress) async -> Void = { [weak self] update in
                    await self?.pipelineDidUpdate(id: id, track: track, index: index, update: update, progress: progress, isLive: isLive)
                }
                if isLive {
                    // Someone is watching the words appear, and TinyASR is light: no waiting for a quiet Mac.
                    // On a call the microphone's main voice is "Me", so only other recordings compare voices.
                    let withCall = track.source == .microphone && sources.count > 1
                    let transcriber = LiveTrackTranscriber(source: source, engine: engine, diarizer: diarizer,
                                                           voices: withCall ? nil : voiceprints, isRoom: track.source != .system)
                    group.addTask(priority: .userInitiated) {
                        (index, try await transcriber.run(onPreparation: { [weak self] state in
                            Task { @MainActor in self?.liveModelChanged(state, id: id) }
                        }, onProgress: report))
                    }
                    continue
                }
                let checkpoint = store.loadCheckpoint(for: transcript, track: track)
                // Every track, the microphone included: more than one person can be in the room.
                let diarization = try? await diarizer.makeStream()
                let transcriber = TrackTranscriber(source: source, engine: engine, diarization: diarization, planner: .file,
                                                   shouldPause: { ResourceGovernor.currentPauseReason() })
                // Background priority: the user's apps always come first.
                group.addTask(priority: .utility) {
                    (index, try await transcriber.run(resume: checkpoint?.segments ?? [],
                                                      resumeUntil: checkpoint?.committedUntil ?? 0) { await report($0.liveTrackProgress) })
                }
            }
            var results: [Int: TrackTranscriber.Result] = [:]
            for try await (index, result) in group { results[index] = result }
            return results
        }

        // Every word is in; who said what (and the echo check) can take a while on a long call.
        if !(isLive && liveRecordingID == id) { activity[id] = .identifyingSpeakers }
        guard let current = self.transcript(id) else { return }
        let offsets = sources.map { pair in current.tracks.first { $0.fileName == pair.0.fileName }?.offset ?? pair.0.offset }
        let ordered = sources.indices.map { results[$0]! }
        // Off the main thread: the echo check reads audio for each line, and a long call has many.
        let segments = await Self.finalSegments(ordered, sources: sources, offsets: offsets, voices: voiceprints, isLive: isLive)
        let language = LanguageWeights.dominant(results.values.map(\.languageWeights).reduce([:], LanguageWeights.merge))
        try Task.checkCancellation()
        update(id, persist: true) {
            $0.segments = segments
            $0.language = language ?? $0.language // final, text-weighted choice replaces live guesses
            $0.status = .done
            if $0.title.hasPrefix(TitleGenerator.recordingPrefix), let suggestion = TitleGenerator.suggestedTitle(from: segments) {
                $0.title = suggestion
            }
        }
        store.clearCheckpoints(for: current)
        if pendingFollowUp != nil, isLive || liveRecordingID == nil { applyPendingFollowUp(to: id) }
        // Learn who sounds like whom, and recognize people the app already knows.
        Task(priority: .utility) { await learnVoices(of: id, recognize: true) }
    }

    /// The most the progress shows before the transcript is finished.
    static let mostShownWhileWorking = 0.99

    private func liveModelChanged(_ state: SpeechPreparation, id: Transcript.ID) {
        guard liveRecordingID == id else { return }
        switch state {
        case .downloading(let fraction): activity[id] = .gettingReady(fraction)
        case .loading: activity[id] = .gettingReady(nil)
        case .ready: activity[id] = .live
        }
    }

    private func pipelineDidUpdate(id: Transcript.ID, track: AudioTrack, index: Int, update progressUpdate: LiveTrackProgress,
                                   progress: PipelineProgress, isLive: Bool) async {
        guard let transcript = self.transcript(id) else { return }
        if isLive {
            let offset = transcript.tracks.first { $0.fileName == track.fileName }?.offset ?? track.offset
            topicGraphs[id]?.receive(progressUpdate, track: index, offset: offset)
        }
        // Live: the call side's lines so far (already merged on the shared clock).
        let callSpeech = transcript.segments.filter { !SpeakerID.isOnMicrophone($0.speaker) }
            .map { (start: $0.start - track.offset, end: $0.end - track.offset) }
        let withCall = transcript.tracks.contains { $0.source == .system }
        progress.revision += 1
        let revision = progress.revision
        let others = progress.tracks
        // Off the main thread: this looks at the whole conversation again, several times a second.
        let (labeled, merged) = await Task.detached(priority: .userInitiated) {
            let segments = progressUpdate.committed + progressUpdate.pending
            let labeled = TrackMerger.Track(source: track.source, offset: track.offset, segments: Self.label(
                segments, track: track, turns: progressUpdate.turns, withCall: withCall, callSpeech: callSpeech))
            var tracks = others
            tracks[index] = labeled
            return (labeled, TrackMerger.merge(tracks.compactMap { $0 }))
        }.value
        guard self.transcript(id)?.status == .transcribing else { return }
        progress.tracks[index] = labeled
        // Count text still being decoded too: a whole file can be a single window, and progress
        // must move while it's being worked on, not jump from 0 to 100.
        let reached = max(progressUpdate.committedUntil, progressUpdate.pending.last?.end ?? 0)
        progress.fraction[index] = progressUpdate.availableDuration > 0
            ? min(1, max(progress.fraction[index], reached / progressUpdate.availableDuration)) : 0
        // The other track may have been merged with newer text meanwhile; its next update includes this one.
        if revision == progress.revision {
            update(id, persist: false) {
                if $0.segments != merged { $0.segments = merged }
                $0.language = isLive ? progressUpdate.language ?? $0.language : $0.language ?? progressUpdate.language
            }
        }
        // The tail of a stopped recording still feeds its meeting, unless a new recording took over.
        if isLive, copilotSettings.intents, liveRecordingID == id || liveIntents?.meetingID == id {
            let committed = Self.label(progressUpdate.committed, track: track, turns: progressUpdate.turns,
                withCall: transcript.tracks.contains { $0.source == .system }, callSpeech: callSpeech)
            receiveIntentSegments(id: id, track: track.fileName,
                committed: TrackMerger.merge([TrackMerger.Track(source: track.source, offset: track.offset, segments: committed)]),
                startedAt: progress.startedAt, committedAt: Date())
        }
        // 100% only once it's really done: the last window can still be decoding, and speakers
        // are worked out after that.
        let shown = min(progress.overall, Self.mostShownWhileWorking)
        if let reason = progressUpdate.pausedReason {
            activity[id] = .paused(reason, progress: isLive && liveRecordingID == id ? nil : shown)
        } else {
            // After Stop, the rest of a live transcription is ordinary progress with time left.
            activity[id] = isLive && liveRecordingID == id ? .live : .transcribing(shown)
        }
        let isDue = !isLive || Date().timeIntervalSince(progress.checkpointed[index]) > 15
        if isLive ? isDue : progressUpdate.pending.isEmpty {
            progress.checkpointed[index] = Date()
            try? store.saveCheckpoint(
                TrackCheckpoint(committedUntil: progressUpdate.committedUntil, segments: progressUpdate.committed,
                                language: progressUpdate.language),
                for: transcript, track: track
            )
        }
    }

    /// Speakers, echo removal, and one thread in order, from each track's transcription.
    nonisolated static func finalSegments(_ results: [TrackTranscriber.Result], sources: [(AudioTrack, AudioSource)],
                                          offsets: [TimeInterval], voices: VoiceprintEngine, isLive: Bool) async -> [Segment] {
        let withCall = sources.contains { $0.0.source == .system }
        let callSpeech = Self.callSpeech(sources: sources.map(\.0), offsets: offsets, segments: sources.indices.map { results[$0].segments })
        var turns: [[SpeakerTurn]] = []
        for index in sources.indices {
            // Any track can hold many people: tell them apart by voice. Only on a call does the
            // microphone keep its own rules, for "Me" and people in the room.
            guard !(withCall && sources[index].0.source == .microphone) else {
                turns.append(results[index].turns)
                continue
            }
            // One microphone, live: the last look at the voices already covered all of it.
            if isLive, sources[index].0.source == .microphone {
                turns.append(results[index].turns)
                continue
            }
            let separated = await separatedTurns(results[index].rawTurns, fallback: results[index].turns, isCall: sources[index].0.source == .system,
                                                 source: sources[index].1, voices: voices)
            // Numbers people already saw (and may have named) while recording stay the same.
            turns.append(isLive ? SpeakerContinuity.align(separated, to: results[index].turns) : separated)
        }
        var labeled = sources.indices.map {
            Self.label(results[$0].segments, track: sources[$0].0, turns: turns[$0], withCall: withCall, callSpeech: callSpeech)
        }
        if let mic = sources.firstIndex(where: { $0.0.source == .microphone }),
           let system = sources.firstIndex(where: { $0.0.source == .system }) {
            labeled[mic] = await removeSpeakerBleed(mic: labeled[mic], micSource: sources[mic].1, micOffset: offsets[mic],
                                                   system: labeled[system], systemSource: sources[system].1, systemOffset: offsets[system])
        }
        let tracks = sources.indices.map { index in
            TrackMerger.Track(source: sources[index].0.source, offset: offsets[index], segments: labeled[index])
        }
        // Overlapping turns are split where the other person cut in, so the thread reads in order.
        return Interleaver.interleave(TrackMerger.merge(tracks))
    }

    /// Drops microphone lines that are only the call coming out of the speakers: their loudness
    /// follows the system channel. Lines where you really spoke over the call are kept.
    nonisolated private static func removeSpeakerBleed(mic: [RawSegment], micSource: AudioSource, micOffset: TimeInterval,
                                    system: [RawSegment], systemSource: AudioSource, systemOffset: TimeInterval) async -> [RawSegment] {
        var kept: [RawSegment] = []
        for segment in mic {
            let start = segment.start + micOffset, end = segment.end + micOffset
            let overlapsCall = system.contains { $0.start + systemOffset < end && start < $0.end + systemOffset }
            if overlapsCall,
               let micAudio = try? await micSource.read(from: segment.start, to: segment.end),
               let callAudio = try? await systemSource.read(from: start - systemOffset, to: end - systemOffset),
               EchoDetector.isBleed(mic: micAudio, system: callAudio) {
                continue
            }
            kept.append(segment)
        }
        return kept
    }

    /// On the microphone, the main voice is "Me" and anyone else in the room keeps their own
    /// label; the call side and imported files use speaker detection as is.
    nonisolated static func label(_ segments: [RawSegment], track: AudioTrack, turns: [SpeakerTurn], withCall: Bool,
                      callSpeech: [(start: TimeInterval, end: TimeInterval)] = []) -> [RawSegment] {
        guard track.source == .microphone else { return SpeakerAssigner.assign(segments, turns: turns) }
        return withCall ? MicSpeakers.labelWithCall(segments, turns: turns, callSpeech: callSpeech)
                        : MicSpeakers.labelAlone(segments, turns: turns)
    }

    /// When the call side was talking, on the microphone track's clock.
    nonisolated static func callSpeech(sources: [AudioTrack], offsets: [TimeInterval], segments: [[RawSegment]]) -> [(start: TimeInterval, end: TimeInterval)] {
        guard let mic = sources.firstIndex(where: { $0.source == .microphone }),
              let system = sources.firstIndex(where: { $0.source == .system }) else { return [] }
        let shift = offsets[system] - offsets[mic]
        return segments[system].map { (start: $0.start + shift, end: $0.end + shift) }
    }

    private func relabelSpeakers(in transcript: Transcript, speakerCount: Int?) async throws -> [Segment] {
        let tracks = transcript.tracks.map { ($0, store.audioURL(for: transcript, track: $0)) }
        return try await Self.relabeled(transcript.segments, tracks: tracks, diarizer: diarizer, voices: voiceprints,
                                        speakerCount: speakerCount)
    }

    /// Everyone in `raw` told apart by how they sound (see `RoomVoices`, and `VoiceSeparator` for the
    /// far side of a call), or `fallback` (the
    /// speaker model's own turns) if the voice model can't run.
    nonisolated static func separatedTurns(_ raw: [SpeakerTurn], fallback: [SpeakerTurn], isCall: Bool, speakerCount: Int? = nil,
                                           source: AudioSource, voices: VoiceprintEngine) async -> [SpeakerTurn] {
        guard !raw.isEmpty else { return fallback }
        do {
            guard isCall else {
                let room = RoomListener(engine: voices)
                let duration = try await source.availableDuration()
                for start in stride(from: 0, to: duration, by: 60) {
                    try await room.append(try await source.read(from: start, to: min(duration, start + 60)))
                }
                let found = room.turns(speech: raw, count: speakerCount)
                return found.isEmpty ? fallback : found
            }
            return DiarizationEngine.renumbered(try await voices.separateVoices(turns: raw, speakerCount: speakerCount) { start, end in
                try await source.read(from: start, to: end)
            })
        } catch {
            return fallback
        }
    }

    /// Off the main thread: the speaker model runs over the whole recording, seconds per 5-minute
    /// piece, and the app froze while it did.
    nonisolated static func relabeled(_ segments: [Segment], tracks: [(AudioTrack, URL)], diarizer: DiarizationEngine,
                                      voices: VoiceprintEngine, speakerCount: Int?) async throws -> [Segment] {
        var turns: [SpeakerTurn] = []
        let withCall = tracks.contains { $0.0.source == .system }
        // With a call, the count applies to the call side; the mic's voices stay as they are.
        // A mic-only recording is an in-person conversation: its voices are what's being counted.
        for (track, url) in tracks where !(withCall && track.source == .microphone) {
            let source = FileAudioSource(url: url)
            let stream = try await diarizer.makeStream()
            let duration = try await source.availableDuration()
            for start in stride(from: 0.0, to: duration, by: 300) {
                try Task.checkCancellation()
                try stream.append(try await source.read(from: start, to: min(duration, start + 300)))
            }
            try stream.finish()
            let found = await separatedTurns(stream.rawTurns(), fallback: stream.turns(speakerCount: speakerCount),
                                             isCall: track.source == .system,
                                             speakerCount: speakerCount, source: source, voices: voices)
            try Task.checkCancellation()
            turns += found.map {
                SpeakerTurn(start: $0.start + track.offset, end: $0.end + track.offset, speaker: $0.speaker)
            }
        }
        guard !turns.isEmpty else { return segments }
        let mine = withCall ? segments.filter { SpeakerID.isOnMicrophone($0.speaker) } : []
        let others = segments
            .filter { !(withCall && SpeakerID.isOnMicrophone($0.speaker)) }
            .map { RawSegment(start: $0.start, end: $0.end, text: $0.text, words: $0.words) }
        let relabeled = SpeakerAssigner.assign(others, turns: turns).map {
            Segment(start: $0.start, end: $0.end, text: $0.text, speaker: $0.speaker, words: $0.words)
        }
        return (mine + relabeled).sorted { $0.start < $1.start }
    }

    nonisolated func reportPreparation(_ state: SpeechPreparation) {
        Task { @MainActor in self.modelPreparation = state }
    }
}

/// Per-track state of a running pipeline, owned by the main actor.
@MainActor
final class PipelineProgress {
    var tracks: [TrackMerger.Track?]
    var fraction: [Double]
    var checkpointed: [Date]
    /// Goes up with every update, so an older merge never replaces a newer one.
    var revision = 0
    let startedAt: Date

    init(trackCount: Int, startedAt: Date) {
        self.startedAt = startedAt
        tracks = Array(repeating: nil, count: trackCount)
        fraction = Array(repeating: 0, count: trackCount)
        checkpointed = Array(repeating: .distantPast, count: trackCount)
    }

    var overall: Double {
        fraction.isEmpty ? 0 : fraction.reduce(0, +) / Double(fraction.count)
    }
}
