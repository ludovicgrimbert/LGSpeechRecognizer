//
//  RecognitionSession.swift
//  LGSpeechRecognizer
//

import Foundation

/// What a recognition session reports, in the order it happened.
enum RecognitionEvent: Sendable {
    /// A partial or final result.
    case result(SpeechRecognitionResult)
    /// Recognition failed with a system error.
    case failed(any Error)
    /// The framework ended the task with neither a result nor an error.
    case ended
}

/// One capture-and-recognise run: the microphone and the recognition task of a single
/// transcription.
///
/// `LiveSpeechRecognizer` drives a session and never touches the Speech or audio frameworks
/// itself, so its behaviour (ordering, restart, release) is tested with a fake session and no
/// microphone. The real one is `SystemRecognitionSession`.
protocol RecognitionSession: Sendable {
    /// Starts capturing and recognising; called once. Throws a ``SpeechRecognitionError`` when
    /// the session cannot start, after releasing whatever it had set up.
    ///
    /// `onEvent` is called one event at a time and in order, on a thread of the session's
    /// choosing, possibly before `start` returns. Events may still arrive after ``stop()``.
    func start(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) async throws

    /// Asks the session to release everything it holds and returns at once. Callable from any
    /// thread, at any time (before, during or after `start`) and more than once.
    func stop()

    /// Returns once every ``stop()`` requested so far has completed.
    func waitUntilStopped() async
}
