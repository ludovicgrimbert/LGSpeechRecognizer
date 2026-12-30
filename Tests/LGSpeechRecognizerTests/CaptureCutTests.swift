//
//  CaptureCutTests.swift
//  LGSpeechRecognizerTests
//
//  What happens when the microphone capture is cut from outside (a phone call, the audio
//  hardware changing…): which notifications count as a cut, and how the recognition task's
//  callbacks are reported before, during and after one. The real session only wires the two
//  together around the audio engine, which needs a device.
//

import AVFoundation
import os
import Testing
@testable import LGSpeechRecognizer

/// What a reporter or an observer told its session, in order.
private final class Recorder: Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [String]())

    var all: [String] { entries.withLock { $0 } }

    func record(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    func record(_ event: RecognitionEvent) {
        switch event {
        case .result(let result): record(result.isFinal ? "final: \(result.bestTranscription.formattedString)" : "partial: \(result.bestTranscription.formattedString)")
        case .failed: record("failed")
        case .ended: record("ended")
        }
    }
}

@Suite("RecognitionReporter")
struct RecognitionReporterTests {

    private struct SystemFailure: Error {}

    private let recorder = Recorder()

    private func makeReporter() -> RecognitionReporter {
        RecognitionReporter(onEvent: { [recorder] in recorder.record($0) })
    }

    @Test("while live, reports results, failures and an empty callback as they are")
    func liveSession() {
        let reporter = makeReporter()
        reporter.taskCalledBack(result: .heard("un"), error: nil)
        reporter.taskCalledBack(result: .heard("un deux", isFinal: true), error: nil)
        reporter.taskCalledBack(result: nil, error: SystemFailure())
        reporter.taskCalledBack(result: nil, error: nil)
        #expect(recorder.all == ["partial: un", "final: un deux", "failed", "ended"])
    }

    @Test("once the capture is cut, the final result still comes through")
    func cutThenFinalResult() {
        let reporter = makeReporter()
        reporter.taskCalledBack(result: .heard("un"), error: nil)
        #expect(reporter.captureWasCut())
        reporter.taskCalledBack(result: .heard("un deux", isFinal: true), error: nil)
        #expect(recorder.all == ["partial: un", "final: un deux"])
    }

    @Test("once the capture is cut, an error ends the transcription instead of failing it")
    func cutThenError() {
        let reporter = makeReporter()
        #expect(reporter.captureWasCut())
        reporter.taskCalledBack(result: nil, error: SystemFailure())
        #expect(recorder.all == ["ended"])
    }

    @Test("a capture is cut once: the second signal has nothing to do")
    func cutOnlyOnce() {
        let reporter = makeReporter()
        #expect(reporter.captureWasCut())
        #expect(reporter.captureWasCut() == false)
    }

    @Test("giving up on the final result ends the transcription, only after a cut")
    func givingUpOnTheFinalResult() {
        let reporter = makeReporter()
        reporter.stopWaitingForFinalResult()
        #expect(recorder.all.isEmpty)

        #expect(reporter.captureWasCut())
        reporter.stopWaitingForFinalResult()
        #expect(recorder.all == ["ended"])
    }

    @Test("once released, reports nothing and cannot be cut")
    func releasedSession() {
        let reporter = makeReporter()
        reporter.close()
        reporter.taskCalledBack(result: .heard("en retard"), error: nil)
        reporter.taskCalledBack(result: nil, error: CancellationError())
        reporter.stopWaitingForFinalResult()
        #expect(reporter.captureWasCut() == false)
        #expect(recorder.all.isEmpty)
    }

    @Test("released while waiting for the final result, it does not end the transcription twice")
    func releasedWhileWaiting() {
        let reporter = makeReporter()
        #expect(reporter.captureWasCut())
        reporter.close()
        reporter.stopWaitingForFinalResult()
        #expect(recorder.all.isEmpty)
    }
}

@Suite("CaptureCutObserver")
struct CaptureCutObserverTests {

    // Their own notification centre: tests run in parallel and must not hear each other.
    private let center = NotificationCenter()
    private let engine = NSObject()
    private let recorder = Recorder()

    private func makeObserver() -> CaptureCutObserver {
        CaptureCutObserver(engine: engine, center: center) { [recorder] in
            recorder.record("cut")
        }
    }

    private func interruption(_ type: AVAudioSession.InterruptionType) -> Notification {
        Notification(name: AVAudioSession.interruptionNotification,
                     object: nil,
                     userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
    }

    @Test("the engine stopping itself on a hardware change is a cut, for this engine only")
    func engineConfigurationChange() {
        let observer = makeObserver()
        center.post(name: .AVAudioEngineConfigurationChange, object: NSObject())
        #expect(recorder.all.isEmpty)
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        #expect(recorder.all == ["cut"])
        observer.invalidate()
    }

    @Test("the media services restarting is a cut")
    func mediaServicesReset() {
        let observer = makeObserver()
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        #expect(recorder.all == ["cut"])
        observer.invalidate()
    }

    @Test("an interruption is a cut when it begins, not when it ends")
    func interruptionType() {
        #expect(CaptureCutObserver.isInterruptionStart(interruption(.began)))
        #expect(CaptureCutObserver.isInterruptionStart(interruption(.ended)) == false)
        #expect(CaptureCutObserver.isInterruptionStart(Notification(name: AVAudioSession.interruptionNotification)) == false)
    }

    @Test("the system deactivating the audio session is a cut")
    func deactivationBySystem() {
        let observer = makeObserver()
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            // The system builds the context of a real deactivation; a test cannot. What is
            // decided from it is checked on its own, and a notification without one is ignored.
            #expect(CaptureCutObserver.isSystemDeactivation(.system))
            #expect(CaptureCutObserver.isSystemDeactivation(.app) == false)
            #expect(CaptureCutObserver.isSystemDeactivation(nil) == false)
            center.post(name: AVAudioSession.didBecomeInactiveNotification, object: nil)
            #expect(recorder.all.isEmpty)
            // The notification iOS 27 deprecates is no longer listened to.
            center.post(interruption(.began))
            #expect(recorder.all.isEmpty)
            observer.invalidate()
            return
        }
        #endif
        center.post(interruption(.ended))
        #expect(recorder.all.isEmpty)
        center.post(interruption(.began))
        #expect(recorder.all == ["cut"])
        observer.invalidate()
    }

    @Test("stops listening once invalidated, and when released")
    func invalidation() {
        let observer = makeObserver()
        observer.invalidate()
        observer.invalidate()
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

        var released: CaptureCutObserver? = makeObserver()
        #expect(released != nil)
        released = nil
        center.post(name: .AVAudioEngineConfigurationChange, object: engine)

        #expect(recorder.all.isEmpty)
    }
}
