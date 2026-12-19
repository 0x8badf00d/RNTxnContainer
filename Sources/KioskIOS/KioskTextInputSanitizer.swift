#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Enforces structural iOS text-input privacy hygiene across all `UITextField` and `UITextView`
/// controls in the kiosk app (PRD §4 FR-7, §5).
///
/// Disables keyboard learning, autocorrection, spell-checking, smart punctuation, AutoFill,
/// QuickType shortcut bar buttons, iOS 17+ inline predictions, and iOS 18+ Apple Intelligence
/// Writing Tools so customer PII is never cached in OS keyboard lexicons or predictive buffers.
@available(iOS 16.0, *)
@MainActor
public final class KioskTextInputSanitizer {
    private struct ObserverTokenBox: @unchecked Sendable {
        let rawToken: NSObjectProtocol
    }

    private let observersBox = LockedBox<[ObserverTokenBox]>([])
    private var isInstalled: Bool = false

    public init() {}

    deinit {
        let tokens = observersBox.exchange([])
        for entry in tokens {
            NotificationCenter.default.removeObserver(entry.rawToken)
        }
    }

    /// Idempotently installs global `NotificationCenter` hooks that sanitize every `UITextField`
    /// and `UITextView` the moment editing begins.
    public func install() {
        guard !isInstalled else { return }
        isInstalled = true

        let textFieldObserver = NotificationCenter.default.addObserver(
            forName: UITextField.textDidBeginEditingNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let textField = notification.object as? UITextField else { return }
            MainActor.assumeIsolated {
                self?.sanitize(textField)
            }
        }

        let textViewObserver = NotificationCenter.default.addObserver(
            forName: UITextView.textDidBeginEditingNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let textView = notification.object as? UITextView else { return }
            MainActor.assumeIsolated {
                self?.sanitize(textView)
            }
        }

        observersBox.write([
            ObserverTokenBox(rawToken: textFieldObserver),
            ObserverTokenBox(rawToken: textViewObserver),
        ])
    }

    public func uninstall() {
        let tokens = observersBox.exchange([])
        for entry in tokens {
            NotificationCenter.default.removeObserver(entry.rawToken)
        }
        isInstalled = false
    }

    public func sanitize(_ textField: UITextField) {
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.smartQuotesType = .no
        textField.smartDashesType = .no
        textField.smartInsertDeleteType = .no
        textField.textContentType = nil
        textField.inputAssistantItem.leadingBarButtonGroups = []
        textField.inputAssistantItem.trailingBarButtonGroups = []

        if #available(iOS 17.0, *) {
            textField.inlinePredictionType = .no
        }
        if #available(iOS 18.0, *) {
            textField.writingToolsBehavior = .none
        }
    }

    public func sanitize(_ textView: UITextView) {
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.textContentType = nil
        textView.inputAssistantItem.leadingBarButtonGroups = []
        textView.inputAssistantItem.trailingBarButtonGroups = []

        if #available(iOS 17.0, *) {
            textView.inlinePredictionType = .no
        }
        if #available(iOS 18.0, *) {
            textView.writingToolsBehavior = .none
        }
    }

    /// Recursively sanitizes all `UITextField` and `UITextView` controls under `rootView`.
    public func sanitizeViewHierarchy(_ rootView: UIView) {
        if let textField = rootView as? UITextField {
            sanitize(textField)
        } else if let textView = rootView as? UITextView {
            sanitize(textView)
        }
        for subview in rootView.subviews {
            sanitizeViewHierarchy(subview)
        }
    }
}
#endif
