#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif
#if canImport(KioskLifecycle)
import KioskLifecycle
#endif

/// Native `UIWindow` subclass capturing all customer interaction signals at the OS boundary
/// so `READY -> ACTIVE` flips in 0 ms and the monotonic idle kill switch resets even if JS is busy.
///
/// Captures:
/// - Touch events (`.touches`) and hardware keyboard / HID scanner presses (`.presses`) via `sendEvent(_:)`.
/// - Software/hardware text input changes (`UITextField.textDidChangeNotification`,
///   `UITextView.textDidChangeNotification`).
/// - VoiceOver focus navigation (`UIAccessibility.elementFocusedNotification`).
@available(iOS 16.0, *)
@MainActor
public final class KioskWindow: UIWindow {
    private struct ObserverTokenBox: @unchecked Sendable {
        let rawToken: NSObjectProtocol
    }

    private let activityHandlerBox: LockedBox<@Sendable () -> Void>
    private let observersBox = LockedBox<[ObserverTokenBox]>([])

    public init(
        windowScene: UIWindowScene,
        onUserActivity: @escaping @Sendable () -> Void = { KioskHost.notifyActivity() }
    ) {
        self.activityHandlerBox = LockedBox(onUserActivity)
        super.init(windowScene: windowScene)
        installActivityObservers()
    }

    public init(
        frame: CGRect,
        onUserActivity: @escaping @Sendable () -> Void = { KioskHost.notifyActivity() }
    ) {
        self.activityHandlerBox = LockedBox(onUserActivity)
        super.init(frame: frame)
        installActivityObservers()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for KioskWindow")
    }

    deinit {
        let tokens = observersBox.exchange([])
        for entry in tokens {
            NotificationCenter.default.removeObserver(entry.rawToken)
        }
    }

    public func setUserActivityHandler(_ handler: @escaping @Sendable () -> Void) {
        activityHandlerBox.write(handler)
    }

    public override func sendEvent(_ event: UIEvent) {
        switch event.type {
        case .touches:
            if let touches = event.allTouches, !touches.isEmpty {
                emitUserActivity()
            }
        case .presses:
            emitUserActivity()
        default:
            break
        }
        super.sendEvent(event)
    }

    private func installActivityObservers() {
        let handlerBox = activityHandlerBox

        let textFieldToken = NotificationCenter.default.addObserver(
            forName: UITextField.textDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            handlerBox.read()()
        }

        let textViewToken = NotificationCenter.default.addObserver(
            forName: UITextView.textDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            handlerBox.read()()
        }

        let voiceOverToken = NotificationCenter.default.addObserver(
            forName: UIAccessibility.elementFocusedNotification,
            object: nil,
            queue: .main
        ) { _ in
            handlerBox.read()()
        }

        observersBox.write([
            ObserverTokenBox(rawToken: textFieldToken),
            ObserverTokenBox(rawToken: textViewToken),
            ObserverTokenBox(rawToken: voiceOverToken),
        ])
    }

    private func emitUserActivity() {
        activityHandlerBox.read()()
    }
}
#endif
