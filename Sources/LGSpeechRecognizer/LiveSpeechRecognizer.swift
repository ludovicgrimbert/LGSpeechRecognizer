//
//  LiveSpeechRecognizer.swift
//  LGSpeechRecognizer
//
//  Created by Ludovic Grimbert on 24/12/2024.
//

import AVFoundation
import Speech

/// The real recogniser: the microphone feeding Apple's `SFSpeechRecognizer`, one transcription
/// at a time.
///
/// The actor only keeps track of the transcription in progress. The Speech and audio objects
/// live in a session tied to that transcription's stream: whatever ends the stream (a final
/// result, an error, ``stop()``, a newer transcription, the consumer leaving its loop, or this
/// recogniser being released) releases the microphone, with no further help from the actor.
public actor LiveSpeechRecognizer: SpeechRecognizer {

    private typealias ResultStream = AsyncThrowingStream<SpeechRecognitionResult, any Error>

    private struct ActiveTranscription: Sendable {
        let continuation: ResultStream.Continuation
        let session: any RecognitionSession
    }

    private let makeSession: @Sendable (SpeechRecognitionConfiguration) -> any RecognitionSession
    private var current: ActiveTranscription?

    public init() {
        makeSession = { SystemRecognitionSession(configuration: $0) }
    }

    /// For the tests: the recogniser's behaviour over a fake session, without a microphone.
    init(makeSession: @escaping @Sendable (SpeechRecognitionConfiguration) -> any RecognitionSession) {
        self.makeSession = makeSession
    }

    deinit {
        // Released while transcribing: end the stream, so that its consumer leaves the loop
        // and the session stops.
        current?.continuation.finish()
    }

    // MARK: SpeechRecognizer

    public func requestAuthorization() async -> SpeechAuthorizationStatus {
        let speechStatus = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        let status = SpeechAuthorizationStatus(speechStatus)
        guard status == .authorized else { return status }
        // The historical client never asked for this one, so iOS prompted in the middle of
        // the first transcription — and a refusal left the engine recording silence.
        return await AVAudioApplication.requestRecordPermission() ? .authorized : .microphoneDenied
    }

    public func transcribe(_ configuration: SpeechRecognitionConfiguration) async -> AsyncThrowingStream<SpeechRecognitionResult, any Error> {
        // Ending the previous stream stops its session. Whatever that session still reports
        // afterwards (the cancellation error, a late result) reaches a finished stream.
        current?.continuation.finish()

        let (stream, continuation) = ResultStream.makeStream()
        let session = makeSession(configuration)
        current = ActiveTranscription(continuation: continuation, session: session)
        // Set before the session starts: a handler set on a finished stream would not run.
        continuation.onTermination = { _ in session.stop() }

        do {
            // Results go from the session's callback straight into the stream: a task per
            // result would let them overtake each other.
            try await session.start { event in
                switch event {
                case .result(let result):
                    continuation.yield(result)
                    if result.isFinal {
                        continuation.finish()
                    }
                case .failed(let error):
                    continuation.finish(throwing: SpeechRecognitionError.recognitionFailed(underlying: error))
                case .ended:
                    continuation.finish()
                }
            }
        } catch {
            continuation.finish(throwing: error)
        }
        return stream
    }

    public func stop() async {
        guard let current else { return }
        self.current = nil
        current.continuation.finish()
        // The microphone is released when this returns, as it always was.
        await current.session.waitUntilStopped()
    }
}
