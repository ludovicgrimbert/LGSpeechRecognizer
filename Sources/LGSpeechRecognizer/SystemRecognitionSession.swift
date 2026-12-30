//
//  SystemRecognitionSession.swift
//  LGSpeechRecognizer
//

import AVFoundation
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

    /// How long the final result is waited for once the capture has been cut.
    private static let finalResultTimeout: DispatchTimeInterval = .seconds(3)

    private let configuration: SpeechRecognitionConfiguration

    // Only touched on `queue`.
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var reporter: RecognitionReporter?
    private var cutObserver: CaptureCutObserver?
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

        let reporter = RecognitionReporter(onEvent: onEvent)
        self.reporter = reporter
        self.recognizer = recognizer
        self.request = request
        // The handler runs on the recogniser's queue, one call at a time, so the events keep
        // the order the framework produced them in. Keep it out of any actor: a handler that
        // captured an actor's `self` would be isolated to it, and Swift traps when the
        // framework then calls it from its own queue.
        recognitionTask = recognizer.recognitionTask(with: request) { result, error in
            // Converted here: the SF classes are not Sendable, the structs are.
            reporter.taskCalledBack(result: result.map(SpeechRecognitionResult.init), error: error)
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        audioEngine = engine
        cutObserver = CaptureCutObserver(engine: engine) { [weak self] in
            self?.captureWasCut()
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw SpeechRecognitionError.audioEngineFailed(underlying: error)
        }
    }

    // MARK: Capture cut from outside

    /// A phone call, the audio hardware changing…: the microphone no longer feeds the
    /// recognition. End the audio so that the recogniser delivers its final result for what
    /// was said so far, which ends the transcription as a completed one does.
    ///
    /// Called on the thread that posted the notification, hence the hop.
    private func captureWasCut() {
        Self.queue.async { [self] in
            guard !isStopped, let reporter, reporter.captureWasCut() else { return }
            stopCapturing()
            request?.endAudio()
            request = nil
            // The recogniser answers with the final result or with an error; should it stay
            // silent, the transcription still ends.
            Self.queue.asyncAfter(deadline: .now() + Self.finalResultTimeout) {
                reporter.stopWaitingForFinalResult()
            }
        }
    }

    // MARK: Stopping

    private func stopCapturing() {
        audioEngine?.stop()
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine = nil
    }

    private func release() {
        reporter?.close()
        reporter = nil
        cutObserver?.invalidate()
        cutObserver = nil
        stopCapturing()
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
