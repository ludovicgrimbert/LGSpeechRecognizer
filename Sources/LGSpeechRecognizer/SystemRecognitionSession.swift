//
//  SystemRecognitionSession.swift
//  LGSpeechRecognizer
//

import AVFoundation
import os
import Speech

/// The real session: an `AVAudioEngine` tap on the microphone feeding one `SFSpeechRecognizer`
/// task.
///
/// `@unchecked Sendable`: the Speech and audio objects are not Sendable. They are created,
/// used and released on ``queue`` only, and nothing else reads the mutable state below.
final class SystemRecognitionSession: RecognitionSession, @unchecked Sendable {

    /// Every session starts and stops on this one serial queue, because they all share the
    /// app's `AVAudioSession`: the session a new transcription replaces is fully released
    /// before the new one configures the audio session, in the order the calls were made.
    /// It also keeps the blocking calls (engine start and stop, audio session activation) off
    /// the caller's thread, which is the main one when a view model cancels its transcription.
    private static let queue = DispatchQueue(label: "LGSpeechRecognizer.session")

    private let configuration: SpeechRecognitionConfiguration
    /// Closed when the session is released, so that nothing is reported from then on: the
    /// recognition task that `release()` cancels calls back once more, with an error, and
    /// that error must not be taken for the reason the transcription ended.
    private let forwardsEvents = OSAllocatedUnfairLock(initialState: true)

    // Only touched on `queue`.
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var deactivatesAudioSession = false
    private var isStopped = false

    init(configuration: SpeechRecognitionConfiguration) {
        self.configuration = configuration
    }

    // MARK: RecognitionSession

    func start(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            Self.queue.async { [self] in
                guard !isStopped else {
                    continuation.resume()
                    return
                }
                do {
                    try begin(onEvent: onEvent)
                    continuation.resume()
                } catch {
                    release()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        Self.queue.async { [self] in
            guard !isStopped else { return }
            isStopped = true
            release()
        }
    }

    func waitUntilStopped() async {
        // The queue is serial: this runs after every stop already enqueued.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.queue.async { continuation.resume() }
        }
    }

    // MARK: Starting

    private func begin(onEvent: @escaping @Sendable (RecognitionEvent) -> Void) throws {
        let speechStatus = SpeechAuthorizationStatus(SFSpeechRecognizer.authorizationStatus())
        guard speechStatus == .authorized else {
            throw SpeechRecognitionError.notAuthorized(speechStatus)
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw SpeechRecognitionError.notAuthorized(.microphoneDenied)
        }

        guard let recognizer = SFSpeechRecognizer(locale: configuration.locale), recognizer.isAvailable else {
            throw SpeechRecognitionError.recognizerUnavailable(locale: configuration.locale)
        }
        if configuration.requiresOnDeviceRecognition, !recognizer.supportsOnDeviceRecognition {
            throw SpeechRecognitionError.onDeviceRecognitionUnsupported(locale: configuration.locale)
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = configuration.reportsPartialResults
        request.requiresOnDeviceRecognition = configuration.requiresOnDeviceRecognition
        request.taskHint = configuration.taskHint.sfValue
        request.contextualStrings = configuration.contextualStrings

        if configuration.audioSession == .recording {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: .duckOthers)
                try session.setActive(true, options: .notifyOthersOnDeactivation)
            } catch {
                throw SpeechRecognitionError.audioSessionFailed(underlying: error)
            }
            deactivatesAudioSession = true
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        // Installing a tap with a 0 Hz / 0-channel format is a fatal AVAudioEngine assertion.
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeechRecognitionError.invalidInputFormat
        }

        self.recognizer = recognizer
        self.request = request
        // The handler runs on the recogniser's queue, one call at a time, so the events keep
        // the order the framework produced them in. Keep it out of any actor: a handler that
        // captured an actor's `self` would be isolated to it, and Swift traps when the
        // framework then calls it from its own queue.
        recognitionTask = recognizer.recognitionTask(with: request) { [forwardsEvents] result, error in
            guard forwardsEvents.withLock({ $0 }) else { return }
            if let result {
                // Converted here: the SF classes are not Sendable, the structs are.
                onEvent(.result(SpeechRecognitionResult(result)))
            } else if let error {
                onEvent(.failed(error))
            } else {
                // Documented as impossible by the framework; ending the stream beats crashing the host app.
                onEvent(.ended)
            }
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        audioEngine = engine
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw SpeechRecognitionError.audioEngineFailed(underlying: error)
        }
    }

    // MARK: Stopping

    private func release() {
        forwardsEvents.withLock { $0 = false }
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        recognizer = nil

        if deactivatesAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            deactivatesAudioSession = false
        }
    }
}
