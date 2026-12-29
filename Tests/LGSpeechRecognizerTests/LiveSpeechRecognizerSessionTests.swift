//
//  LiveSpeechRecognizerSessionTests.swift
//  LGSpeechRecognizerTests
//
//  What `LiveSpeechRecognizer` does with a session, over a fake one: the order of the results,
//  what ends the stream, and that every way of ending it releases the session exactly once.
//

import Testing
@testable import LGSpeechRecognizer

@Suite("LiveSpeechRecognizer over a session", .timeLimit(.minutes(1)))
struct LiveSpeechRecognizerSessionTests {

    private struct SystemFailure: Error {}

    /// Tells whether an object is still alive without keeping it alive.
    private final class WeakReference<Object: AnyObject> {
        private(set) weak var object: Object?
        init(_ object: Object?) { self.object = object }
    }

    /// Everything the stream yields until it ends; rethrows what it ends with.
    private func texts(of stream: AsyncThrowingStream<SpeechRecognitionResult, any Error>) async throws -> [String] {
        var texts: [String] = []
        for try await result in stream {
            texts.append(result.bestTranscription.formattedString)
        }
        return texts
    }

    @Test("yields the results in the order the session reported them, and ends on the final one")
    func resultsKeepTheirOrder() async throws {
        let session = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: session)
        let stream = await recognizer.transcribe()

        let partials = (0..<500).map { "partial \($0)" }
        for partial in partials {
            session.emit(.result(.heard(partial)))
        }
        session.emit(.result(.heard("the end", isFinal: true)))
        session.emit(.result(.heard("after the end")))

        #expect(try await texts(of: stream) == partials + ["the end"])
        #expect(session.startCount == 1)
        #expect(session.stopCount == 1)
    }

    @Test("a recognition failure ends the stream with the system error and releases the session")
    func failureEndsTheStream() async {
        let session = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: session)
        let stream = await recognizer.transcribe()

        session.emit(.result(.heard("un")))
        session.emit(.failed(SystemFailure()))

        var received: [String] = []
        var thrown: (any Error)?
        do {
            for try await result in stream {
                received.append(result.bestTranscription.formattedString)
            }
        } catch {
            thrown = error
        }
        #expect(received == ["un"])
        guard case .recognitionFailed(let underlying)? = thrown as? SpeechRecognitionError else {
            Issue.record("Expected .recognitionFailed, got \(String(describing: thrown))")
            return
        }
        #expect(underlying is SystemFailure)
        #expect(session.stopCount == 1)
    }

    @Test("a task that ends with neither result nor error ends the stream quietly")
    func emptyEndEndsTheStream() async throws {
        let session = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: session)
        let stream = await recognizer.transcribe()

        session.emit(.ended)

        #expect(try await texts(of: stream).isEmpty)
        #expect(session.stopCount == 1)
    }

    @Test("a session that cannot start ends the stream with its error and is released")
    func startFailureEndsTheStream() async {
        let session = FakeRecognitionSession(startError: .invalidInputFormat)
        let recognizer = LiveSpeechRecognizer(sessions: session)

        var thrown: (any Error)?
        do {
            _ = try await texts(of: await recognizer.transcribe())
        } catch {
            thrown = error
        }
        guard case .invalidInputFormat? = thrown as? SpeechRecognitionError else {
            Issue.record("Expected .invalidInputFormat, got \(String(describing: thrown))")
            return
        }
        #expect(session.stopCount == 1)
    }

    @Test("a restarted transcription is not ended by what the previous one still reports")
    func restartIgnoresThePreviousSession() async throws {
        let first = FakeRecognitionSession()
        let second = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: first, second)

        let firstStream = await recognizer.transcribe()
        first.emit(.result(.heard("avant")))
        let secondStream = await recognizer.transcribe()
        #expect(first.stopCount == 1)

        // What a cancelled recognition task does: it calls back once more, with an error.
        first.emit(.failed(CancellationError()))
        first.emit(.result(.heard("en retard")))
        second.emit(.result(.heard("après")))
        second.emit(.result(.heard("après la relance", isFinal: true)))

        #expect(try await texts(of: firstStream) == ["avant"])
        #expect(try await texts(of: secondStream) == ["après", "après la relance"])
        #expect(first.stopCount == 1)
        #expect(second.stopCount == 1)
    }

    @Test("stop() ends the stream, releases the session, and can be called again")
    func stopEndsTheStream() async throws {
        let session = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: session)
        let stream = await recognizer.transcribe()

        session.emit(.result(.heard("un")))
        await recognizer.stop()
        #expect(session.stopCount == 1)
        session.emit(.result(.heard("en retard")))
        await recognizer.stop()

        #expect(try await texts(of: stream) == ["un"])
        #expect(session.stopCount == 1)
    }

    @Test("releasing the recogniser while transcribing ends the stream and releases the session")
    func releasingTheRecognizerEndsTheStream() async throws {
        let session = FakeRecognitionSession()
        var recognizer: LiveSpeechRecognizer? = LiveSpeechRecognizer(sessions: session)
        let released = WeakReference(recognizer)
        let stream = try #require(await recognizer?.transcribe())

        session.emit(.result(.heard("un")))
        recognizer = nil

        // Reaching the next line is the point: nobody called stop().
        #expect(try await texts(of: stream) == ["un"])
        // A running session must not keep its recogniser alive.
        #expect(released.object == nil)
        #expect(session.stopCount == 1)
    }

    @Test("a consumer that is cancelled releases the session without calling stop()")
    func cancelledConsumerReleasesTheSession() async {
        let session = FakeRecognitionSession()
        let recognizer = LiveSpeechRecognizer(sessions: session)
        let stream = await recognizer.transcribe()

        let consumer = Task {
            for try await _ in stream {}
        }
        consumer.cancel()
        _ = await consumer.result

        #expect(session.stopCount == 1)
    }
}
