// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GrindowCore",
    platforms: [.macOS(.v13)],
    products: [.library(name: "GrindowCore", targets: ["GrindowCore"])],
    targets: [
        .target(name: "GrindowCore", path: "Grindow", exclude: [
            "AppDelegate.swift", "GrindowApp.swift", "Views", "Vendor", "Assets.xcassets",
            "Info.plist", "Grindow.entitlements", "Grindow-Bridging-Header.h",
            "Services/SpaceManager.swift", "Services/GestureInterceptor.swift",
            "Services/AccessibilityHelper.swift", "Services/HotkeyManager.swift",
            "Services/MissionControlHelper.swift", "Services/SpaceTransitionAnimator.swift",
            "Services/ObjCExceptionCatcher.h", "Services/ObjCExceptionCatcher.m"
        ], sources: ["Models", "Services/SpaceSwitchCoordinator.swift", "Services/NativeTrackpadGestures.swift"]),
        // Tests use the recorder's wire format without running its command-line entry point.
        .executableTarget(name: "RecordTouches", path: "Scripts", exclude: [
            "vm", "LOCAL-SIGNING.md", "build-local.sh", "setup-local-signing.sh", "test-native.sh"
        ], sources: ["record-touches.swift"]),
        .testTarget(name: "GrindowCoreTests", dependencies: ["GrindowCore", "RecordTouches"],
                    path: "Tests", exclude: ["Native", "Fixtures"])
    ]
)
