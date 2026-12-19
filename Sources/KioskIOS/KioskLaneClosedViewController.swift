#if os(iOS) && canImport(UIKit)
import Foundation
import UIKit
#if canImport(KioskCore)
import KioskCore
#endif

/// Native Shell Screen 2 of 2: Lane Closed / Call Associate UI (PRD §2, §4 FR-8, §5.5).
///
/// Displayed when the reboot-safe Crash Circuit Breaker trips (`>= 3` runtime crashes in `30 s`).
/// Remains active across relaunches until an associate explicitly triggers recovery or logout.
@available(iOS 16.0, *)
@MainActor
public final class KioskLaneClosedViewController: UIViewController {
    public var onAssociateRecoveryTapped: (@MainActor () -> Void)?
    public var onLogoutTapped: (@MainActor () -> Void)?

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let reasonLabel = UILabel()
    private let recoverButton = UIButton(type: .system)
    private let logoutButton = UIButton(type: .system)

    private var currentReason: String

    public init(
        reason: String = "crash_circuit_breaker_tripped",
        onAssociateRecoveryTapped: (@MainActor () -> Void)? = nil,
        onLogoutTapped: (@MainActor () -> Void)? = nil
    ) {
        self.currentReason = reason
        self.onAssociateRecoveryTapped = onAssociateRecoveryTapped
        self.onLogoutTapped = onLogoutTapped
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported for KioskLaneClosedViewController")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureViews()
        applyReason()
    }

    public func updateReason(_ reason: String) {
        currentReason = reason
        if isViewLoaded {
            applyReason()
        }
    }

    // MARK: - Private UI Setup

    private func configureViews() {
        titleLabel.text = "Lane Closed"
        titleLabel.font = UIFont.preferredFont(forTextStyle: .largeTitle)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.accessibilityTraits = .header

        subtitleLabel.text = "Call Associate for assistance."
        subtitleLabel.font = UIFont.preferredFont(forTextStyle: .title3)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        reasonLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        reasonLabel.adjustsFontForContentSizeCategory = true
        reasonLabel.textColor = .tertiaryLabel
        reasonLabel.textAlignment = .center
        reasonLabel.numberOfLines = 0

        var recoverConfig = UIButton.Configuration.filled()
        recoverConfig.title = "Associate Recovery"
        recoverConfig.cornerStyle = .medium
        recoverConfig.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 28, bottom: 14, trailing: 28)
        recoverButton.configuration = recoverConfig
        recoverButton.accessibilityIdentifier = "kiosk.laneClosed.recoverButton"
        recoverButton.addTarget(self, action: #selector(handleRecoverTapped), for: .touchUpInside)

        var logoutConfig = UIButton.Configuration.tinted()
        logoutConfig.title = "Associate Sign Out"
        logoutConfig.cornerStyle = .medium
        logoutConfig.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 24, bottom: 12, trailing: 24)
        logoutButton.configuration = logoutConfig
        logoutButton.accessibilityIdentifier = "kiosk.laneClosed.logoutButton"
        logoutButton.addTarget(self, action: #selector(handleLogoutTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            subtitleLabel,
            reasonLabel,
            recoverButton,
            logoutButton,
        ])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
        ])
    }

    private func applyReason() {
        reasonLabel.text = "Code: \(currentReason)"
    }

    @objc
    private func handleRecoverTapped() {
        onAssociateRecoveryTapped?()
    }

    @objc
    private func handleLogoutTapped() {
        onLogoutTapped?()
    }
}
#endif
