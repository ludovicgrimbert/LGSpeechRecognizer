//
//  RecognitionReporter.swift
//  LGSpeechRecognizer
//

import os

/// Turns what a recognition task calls back with into ``RecognitionEvent``s, according to
/// where its session stands:
///
/// - while the session is live, an error is a failure;
/// - once the capture has been cut from outside (a phone call, the audio hardware changing…),
///   the session ends the audio and waits for the final result. Whatever the task calls back
///   with from then on ends the transcription quietly: an error at that point only says that
///   nothing more could be recognised;
/// - once the session is released, nothing is reported. The task that the release cancels
///   calls back once more, with an error, and that error must not be taken for the reason
///   the transcription ended.
final class RecognitionReporter: Sendable {

    private enum Phase {
        case live, ending, closed
    }

    private let phase = OSAllocatedUnfairLock(initialState: Phase.live)
    private let onEvent: @Sendable (RecognitionEvent) -> Void

    init(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) {
        self.onEvent = onEvent
    }

    /// The recognition task called back, with a result, an error, or neither.
    func taskCalledBack(result: SpeechRecognitionResult?, error: (any Error)?) {
        let phase = phase.withLock { $0 }
        guard phase != .closed else { return }
        if let result {
            onEvent(.result(result))
        } else if let error, phase == .live {
            onEvent(.failed(error))
        } else {
            // An error after the capture was cut, or neither a result nor an error. The
            // framework documents the latter as impossible; ending the stream beats crashing
            // the host app.
            onEvent(.ended)
        }
    }

    /// The capture has been cut: from now on, an error of the task ends the transcription
    /// quietly.
    /// - Returns: `false` when the session was not live any more and there is nothing to do.
    func captureWasCut() -> Bool {
        phase.withLock { phase in
            guard phase == .live else { return false }
            phase = .ending
            return true
        }
    }

    /// The final result did not come after the capture was cut: the transcription ends
    /// without it.
    func stopWaitingForFinalResult() {
        guard phase.withLock({ $0 == .ending }) else { return }
        onEvent(.ended)
    }

    /// The session is released.
    func close() {
        phase.withLock { $0 = .closed }
    }
}
