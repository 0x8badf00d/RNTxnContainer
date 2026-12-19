import UIKit
import KioskCore
import KioskIOS

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(
            name: "Default Configuration",
            sessionRole: connectingSceneSession.role
        )
        config.delegateClass = SceneDelegate.self
        return config
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    private let deviceConfig = KioskDeviceConfig(
        storeId: "store-0101",
        kioskId: "kiosk-lane-01",
        terminalId: "emv-term-01",
        environment: .dev
    )

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        self.window = window
        window.rootViewController = makeRootViewController()
        window.makeKeyAndVisible()
    }

    private func makeRootViewController() -> UIViewController {
        let loginVC = KioskLoginViewController(deviceConfig: deviceConfig)
        let laneClosedVC = KioskLaneClosedViewController(reason: "crash_circuit_breaker_tripped")
        let sessionVC = DemoSessionViewController(deviceConfig: deviceConfig)

        let tabBar = UITabBarController()

        loginVC.tabBarItem = UITabBarItem(
            title: "Login Shell",
            image: UIImage(systemName: "person.badge.key"),
            tag: 0
        )
        sessionVC.tabBarItem = UITabBarItem(
            title: "Active Session",
            image: UIImage(systemName: "cart"),
            tag: 1
        )
        laneClosedVC.tabBarItem = UITabBarItem(
            title: "Lane Closed",
            image: UIImage(systemName: "exclamationmark.triangle"),
            tag: 2
        )

        loginVC.onSignInTapped = { [weak loginVC, weak tabBar] in
            loginVC?.updateErrorMessage(nil)
            loginVC?.setLoading(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                loginVC?.setLoading(false)
                tabBar?.selectedIndex = 1
            }
        }

        sessionVC.onSimulateCrash = { [weak tabBar] in
            tabBar?.selectedIndex = 2
        }
        sessionVC.onSignOut = { [weak tabBar] in
            tabBar?.selectedIndex = 0
        }

        laneClosedVC.onAssociateRecoveryTapped = { [weak tabBar] in
            tabBar?.selectedIndex = 1
        }
        laneClosedVC.onLogoutTapped = { [weak tabBar] in
            tabBar?.selectedIndex = 0
        }

        tabBar.viewControllers = [loginVC, sessionVC, laneClosedVC]
        return tabBar
    }
}

@MainActor
private final class DemoSessionViewController: UIViewController {
    var onSimulateCrash: (@MainActor () -> Void)?
    var onSignOut: (@MainActor () -> Void)?

    private let deviceConfig: KioskDeviceConfig

    init(deviceConfig: KioskDeviceConfig) {
        self.deviceConfig = deviceConfig
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let title = UILabel()
        title.text = "Kiosk Session Active"
        title.font = .preferredFont(forTextStyle: .largeTitle)
        title.textAlignment = .center

        let subtitle = UILabel()
        subtitle.text = "Demo host running KioskIOS native shell\nStore \(deviceConfig.storeId) · Kiosk \(deviceConfig.kioskId) · Terminal \(deviceConfig.terminalId)"
        subtitle.font = .preferredFont(forTextStyle: .body)
        subtitle.textColor = .secondaryLabel
        subtitle.textAlignment = .center
        subtitle.numberOfLines = 0

        var crashConfig = UIButton.Configuration.filled()
        crashConfig.title = "Simulate Crash Breaker (Lane Closed)"
        crashConfig.baseBackgroundColor = .systemOrange
        crashConfig.cornerStyle = .medium
        let crashButton = UIButton(configuration: crashConfig, primaryAction: UIAction { [weak self] _ in
            self?.onSimulateCrash?()
        })

        var signOutConfig = UIButton.Configuration.tinted()
        signOutConfig.title = "End Session & Sign Out"
        signOutConfig.cornerStyle = .medium
        let signOutButton = UIButton(configuration: signOutConfig, primaryAction: UIAction { [weak self] _ in
            self?.onSignOut?()
        })

        let stack = UIStackView(arrangedSubviews: [title, subtitle, crashButton, signOutButton])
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
}
