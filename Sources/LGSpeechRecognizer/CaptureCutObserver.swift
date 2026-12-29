//
//  CaptureCutObserver.swift
//  LGSpeechRecognizer
//

import AVFoundation

/// Tells a running session that its microphone capture has been cut from outside:
///
/// - the system deactivated the audio session (a phone call, Siri, an alarm, another app
///   taking the audio);
/// - the audio hardware changed format (AirPods connecting or leaving, a headset plugged in),
///   upon which `AVAudioEngine` stops itself;
/// - the system's media services restarted, which invalidates every audio object.
///
/// None of them reaches the recognition task: without this, the microphone goes silent and
/// the transcription neither ends nor fails.
final class CaptureCutObserver {

    private let center: NotificationCenter
    private var tokens: [any NSObjectProtocol] = []

    /// The audio session's notifications are taken from any sender: an app has a single
    /// audio session, and nothing documents which object posts the newer ones.
    ///
    /// - Parameters:
    ///   - engine: the engine whose configuration changes matter.
    ///   - center: where the notifications are posted; the tests use their own.
    ///   - onCut: called on the thread that posted the notification. That thread can be an
    ///     internal queue of the engine, which must neither be blocked nor see the engine
    ///     released: hop to another queue before touching the engine.
    init(engine: AnyObject, center: NotificationCenter = .default, onCut: @escaping @Sendable () -> Void) {
        self.center = center
        tokens = [
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                onCut()
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
                onCut()
            }
        ]
        tokens.append(Self.observeDeactivation(in: center, onCut: onCut))
    }

    deinit {
        invalidate()
    }

    /// Stops observing. Harmless when called again.
    func invalidate() {
        tokens.forEach(center.removeObserver)
        tokens = []
    }

    // MARK: Deactivation by the system

    private static func observeDeactivation(in center: NotificationCenter,
                                            onCut: @escaping @Sendable () -> Void) -> any NSObjectProtocol {
        // iOS 27 deprecates the interruption notification for one posted on every deactivation.
        // Its SDK ships with Swift 6.4; an older Xcode does not know these symbols.
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            return center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: nil, queue: nil) { notification in
                if isSystemDeactivation(deactivationSource(of: notification)) {
                    onCut()
                }
            }
        }
        #endif
        return center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { notification in
            if isInterruptionStart(notification) {
                onCut()
            }
        }
    }

    /// Up to iOS 26: the notification is posted when an interruption begins and when it ends.
    static func isInterruptionStart(_ notification: Notification) -> Bool {
        guard let rawValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return false }
        return AVAudioSession.InterruptionType(rawValue: rawValue) == .began
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    static func deactivationSource(of notification: Notification) -> AVAudioSession.DeactivationSource? {
        let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
        return context?.source
    }

    /// From iOS 27: the notification is also posted when the app itself deactivates the audio
    /// session, which every transcription does when it ends. Only the system's deactivations
    /// cut a capture: reacting to the app's own would let the end of one transcription stop
    /// the next.
    @available(iOS 27.0, *)
    static func isSystemDeactivation(_ source: AVAudioSession.DeactivationSource?) -> Bool {
        source == .system
    }
    #endif
}
