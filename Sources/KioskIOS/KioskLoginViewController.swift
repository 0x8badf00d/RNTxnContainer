#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Native Shell Screen 1 of 2: Associate Login Container (PRD §2, §5).
///
/// Minimal native entry screen displayed when no associate is signed in. Launches the
/// interactive PFed OAuth 2.0 + PKCE flow via ``onSignInTapped`` and surfaces sanitized
/// error messages (e.g., `CLOCKED_OUT`, offline fail-closed, or `invalid_grant`).
@available(iOS 16.0, *)
@MainActor
public final class KioskLoginViewController: UIViewController {
    public var onSignInTapped: (@MainActor () -> Void)?

    private let deviceConfig: KioskDeviceConfig?

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let errorLabel = UILabel()
    private let signInButton = UIButton(type: .system)
    private let activityIndicator = UIActivityIndicatorView(style: .medium)

    private var pendingErrorMessage: String?
    private var isAuthenticating: Bool = false

    public init(
        deviceConfig: KioskDeviceConfig? = nil,
        onSignInTapped: (@MainActor () -> Void)? = nil
    ) {
        self.deviceConfig = deviceConfig
        self.onSignInTapped = onSignInTapped
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for KioskLoginViewController")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureViews()
        applyState()
    }

    public func updateErrorMessage(_ message: String?) {
        pendingErrorMessage = message
        if isViewLoaded {
            applyState()
        }
    }

    public func setLoading(_ loading: Bool) {
        isAuthenticating = loading
        if isViewLoaded {
            applyState()
        }
    }

    // MARK: - Private UI Setup

    private func configureViews() {
        titleLabel.text = "Associate Sign In"
        titleLabel.font = UIFont.preferredFont(forTextStyle: .largeTitle)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header

        if let deviceConfig {
            subtitleLabel.text = "Store \(deviceConfig.storeId) · Kiosk \(deviceConfig.kioskId)"
        } else {
            subtitleLabel.text = "Sign in with your associate credentials to open this lane."
        }
        subtitleLabel.font = UIFont.preferredFont(forTextStyle: .body)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        errorLabel.font = UIFont.preferredFont(forTextStyle: .callout)
        errorLabel.adjustsFontForContentSizeCategory = true
        errorLabel.textColor = .systemRed
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        errorLabel.isHidden = true

        var buttonConfig = UIButton.Configuration.filled()
        buttonConfig.title = "Associate Sign In"
        buttonConfig.cornerStyle = .medium
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 28, bottom: 14, trailing: 28)
        signInButton.configuration = buttonConfig
        signInButton.accessibilityIdentifier = "kiosk.login.signInButton"
        signInButton.addTarget(self, action: #selector(handleSignInButtonTapped), for: .touchUpInside)

        activityIndicator.hidesWhenStopped = true

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            subtitleLabel,
            errorLabel,
            signInButton,
            activityIndicator,
        ])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
        ])
    }

    private func applyState() {
        if let message = pendingErrorMessage, !message.isEmpty {
            errorLabel.text = message
            errorLabel.isHidden = false
        } else {
            errorLabel.text = nil
            errorLabel.isHidden = true
        }

        signInButton.isEnabled = !isAuthenticating
        if isAuthenticating {
            activityIndicator.startAnimating()
        } else {
            activityIndicator.stopAnimating()
        }
    }

    @objc
    private func handleSignInButtonTapped() {
        guard !isAuthenticating else { return }
        onSignInTapped?()
    }
}
#endif
