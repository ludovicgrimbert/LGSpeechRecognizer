//
//  FakeRecognitionSession.swift
//  LGSpeechRecognizerTests
//
//  A session with no microphone: the test decides what it reports and when, and reads back
//  how the recogniser started and stopped it.
//

import os
@testable import LGSpeechRecognizer

final class FakeRecognitionSession: RecognitionSession {

    private struct State {
        var onEvent: (@Sendable (RecognitionEvent) -> Void)?
        var startCount = 0
        var stopCount = 0
    }

    private let startError: SpeechRecognitionError?
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameter startError: when set, `start` fails with it, as the real session does
    ///   without permission or without a microphone.
    init(startError: SpeechRecognitionError? = nil) {
        self.startError = startError
    }

    var startCount: Int { state.withLock { $0.startCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }

    /// Reports an event as the framework would, on the calling thread. It still reports after
    /// `stop()`, which the protocol allows: the real session is released a moment after it
    /// is asked to, and a cancelled recognition task calls back once more.
    func emit(_ event: RecognitionEvent) {
        let onEvent = state.withLock { $0.onEvent }
        onEvent?(event)
    }

    // MARK: RecognitionSession

    func start(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) async throws {
        state.withLock {
            $0.startCount += 1
            $0.onEvent = onEvent
        }
        if let startError { throw startError }
    }

    func stop() {
        state.withLock { $0.stopCount += 1 }
    }

    func waitUntilStopped() async {}
}

/// Hands the given sessions out one per transcription, in order.
final class FakeSessionQueue: Sendable {
    private let sessions: [FakeRecognitionSession]
    private let nextIndex = OSAllocatedUnfairLock(initialState: 0)

    init(_ sessions: [FakeRecognitionSession]) {
        self.sessions = sessions
    }

    func next() -> FakeRecognitionSession {
        let index = nextIndex.withLock { index in
            defer { index += 1 }
            return index
        }
        return sessions[index]
    }
}

extension LiveSpeechRecognizer {
    /// A recogniser whose successive transcriptions run over `sessions`.
    init(sessions: FakeRecognitionSession...) {
        let queue = FakeSessionQueue(sessions)
        self.init(makeSession: { _ in queue.next() })
    }
}

extension SpeechRecognitionResult {
    static func heard(_ text: String, isFinal: Bool = false) -> SpeechRecognitionResult {
        SpeechRecognitionResult(
            bestTranscription: Transcription(formattedString: text, segments: []),
            isFinal: isFinal,
            transcriptions: []
        )
    }
}
