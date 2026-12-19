import Foundation

/// Cross-build resource locator supporting both SwiftPM (`Bundle.module`) and CocoaPods framework bundles.
public enum KioskCoreResources: Sendable {
    public static var bundle: Bundle {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle(for: BundleToken.self)
        #endif
    }

    public static var privacyManifestURL: URL? {
        bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
            ?? bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy", subdirectory: "Resources")
    }

    private final class BundleToken {}
}
