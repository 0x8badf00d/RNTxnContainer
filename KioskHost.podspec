require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name         = "KioskHost"
  s.version      = package["version"] || "1.0.0"
  s.summary      = "Native iOS Transaction Container (@internal/kiosk-host) for React Native New Architecture"
  s.description  = <<-DESC
    Two-tier Native iOS Kiosk Session Isolation Platform enforcing associate authentication,
    Airship/Timeclock shift synchronization, split customer networking, pre-booted Bridgeless
    RCTHost lifecycle isolation, structural input hygiene, and hardware peripheral safety hooks.
  DESC
  s.homepage     = "https://github.com/0x8badf00d/RNTxnContainer"
  s.license      = { :type => "Proprietary" }
  s.authors      = { "Kiosk Platform Engineering" => "kiosk-platform@example.com" }
  s.source       = { :git => "https://github.com/0x8badf00d/RNTxnContainer.git", :tag => "v#{s.version}" }

  s.platforms    = { :ios => "16.0" }
  s.swift_version = "6.0"
  s.requires_arc = true

  s.source_files = [
    "Sources/KioskCore/**/*.swift",
    "Sources/KioskAuth/**/*.swift",
    "Sources/KioskTimeclock/**/*.swift",
    "Sources/KioskNetworking/**/*.swift",
    "Sources/KioskLifecycle/**/*.swift",
    "Sources/KioskVerification/**/*.swift",
    "Sources/KioskIOS/**/*.swift",
    "ios/KioskReactNative/**/*.{h,m,mm,swift}"
  ]

  s.public_header_files = [
    "ios/KioskReactNative/**/*.h"
  ]

  s.resource_bundles = {
    "KioskHostPrivacy" => [
      "Sources/KioskCore/Resources/PrivacyInfo.xcprivacy"
    ]
  }

  s.frameworks = [
    "Foundation",
    "UIKit",
    "AuthenticationServices",
    "Security",
    "AVFoundation",
    "CryptoKit"
  ]

  s.pod_target_xcconfig = {
    "DEFINES_MODULE" => "YES",
    "CLANG_CXX_LANGUAGE_STANDARD" => "c++20",
    "SWIFT_STRICT_CONCURRENCY" => "complete"
  }

  if respond_to?(:install_modules_dependencies, true)
    install_modules_dependencies(s)
  else
    s.dependency "React-Core"
  end
end
