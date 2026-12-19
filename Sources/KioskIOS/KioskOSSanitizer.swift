#if os(iOS) && canImport(UIKit)
import AVFoundation
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Native iOS implementation of ``OSSanitizer`` (PRD §4 FR-7, §5).
///
/// Responsible for:
/// - Installing global text-input sanitization (`KioskTextInputSanitizer`).
/// - Dismissing software keyboards and re-sanitizing active input controls on teardown.
/// - Wiping `UIPasteboard.general` (`items = []`).
/// - Halting `AVSpeechSynthesizer` and VoiceOver announcements immediately on teardown.
/// - Presenting an opaque privacy shield on `UIApplication.willResignActiveNotification` and
///   removing it on `UIApplication.didBecomeActiveNotification`.
/// - Reporting and observing `UIAccessibility.isVoiceOverRunning` for the 2.5× idle multiplier.
@available(iOS 16.0, *)
@MainActor
public final class KioskOSSanitizer: OSSanitizer {
    public typealias WindowProvider = @MainActor @Sendable () -> UIWindow?

    public let textInputSanitizer: KioskTextInputSanitizer

    private struct ObserverTokenBox: @unchecked Sendable {
        let rawToken: NSObjectProtocol
    }

    private let speechSynthesizer: AVSpeechSynthesizer
    private let windowProvider: WindowProvider
    private let logger: KioskLogger
    private let lifecycleObserversBox = LockedBox<[ObserverTokenBox]>([])
    private var privacyShieldView: UIView?
    private var hasInstalledGlobalHooks: Bool = false

    public init(
        textInputSanitizer: KioskTextInputSanitizer = KioskTextInputSanitizer(),
        speechSynthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer(),
        windowProvider: @escaping WindowProvider = {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
        },
        logger: KioskLogger = KioskLogger(category: "KioskIOS.OSSanitizer")
    ) {
        self.textInputSanitizer = textInputSanitizer
        self.speechSynthesizer = speechSynthesizer
        self.windowProvider = windowProvider
        self.logger = logger
    }

    deinit {
        let tokens = lifecycleObserversBox.exchange([])
        for entry in tokens {
            NotificationCenter.default.removeObserver(entry.rawToken)
        }
    }

    @MainActor
    public func installGlobalInputSanitization() {
        textInputSanitizer.install()

        guard !hasInstalledGlobalHooks else { return }
        hasInstalledGlobalHooks = true

        let resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.showPrivacyShield()
            }
        }

        let activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hidePrivacyShield()
            }
        }

        lifecycleObserversBox.write([
            ObserverTokenBox(rawToken: resignObserver),
            ObserverTokenBox(rawToken: activeObserver),
        ])
    }

    @MainActor
    public func dismissKeyboardAndSanitize() {
        if let window = windowProvider() {
            window.endEditing(true)
            textInputSanitizer.sanitizeViewHierarchy(window)
        }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    @MainActor
    public func clearClipboard() {
        UIPasteboard.general.items = []
    }

    @MainActor
    public func stopSpeechSynthesis() {
        speechSynthesizer.stopSpeaking(at: .immediate)
        UIAccessibility.post(notification: .announcement, argument: "")
    }

    @MainActor
    public func showPrivacyShield() {
        guard let window = windowProvider() else {
            return
        }
        if let existing = privacyShieldView, existing.superview === window {
            window.bringSubviewToFront(existing)
            return
        }

        let shield = UIView(frame: window.bounds)
        shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        shield.isOpaque = true
        shield.backgroundColor = .systemBackground
        shield.accessibilityElementsHidden = true
        shield.isUserInteractionEnabled = true

        window.addSubview(shield)
        window.bringSubviewToFront(shield)
        privacyShieldView = shield
        logger.debug("Presented opaque privacy shield.")
    }

    @MainActor
    public func hidePrivacyShield() {
        privacyShieldView?.removeFromSuperview()
        privacyShieldView = nil
    }

    @MainActor
    public var isScreenReaderActive: Bool {
        UIAccessibility.isVoiceOverRunning
    }

    @MainActor
    public func observeScreenReaderChanges(
        _ handler: @escaping @Sendable (Bool) -> Void
    ) -> any KioskCancellable {
        let token = NotificationCenter.default.addObserver(
            forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                handler(UIAccessibility.isVoiceOverRunning)
            }
        }
        let tokenBox = LockedBox<ObserverTokenBox?>(ObserverTokenBox(rawToken: token))
        return AnyKioskCancellable {
            if let existing = tokenBox.exchange(nil) {
                NotificationCenter.default.removeObserver(existing.rawToken)
            }
        }
    }
}
#endif
