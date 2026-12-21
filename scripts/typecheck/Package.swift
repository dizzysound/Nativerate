// swift-tools-version:5.9
// Compile-only check of the app's Swift sources without Xcode. Pins match Package.resolved.
// Run: cd scripts/typecheck && ./check.sh
import PackageDescription

let package = Package(
    name: "NativerateTypecheck",
    platforms: [.macOS("15.0")], // the app target is 15.0
    dependencies: [
        .package(url: "https://github.com/JohnSundell/Sweep.git", exact: "0.4.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
        .package(url: "https://github.com/dizzysound/mediaremote-adapter", revision: "2e59752c337a66c532b5e70082427b09a8d63759"),
    ],
    targets: [
        .executableTarget(
            name: "Nativerate",
            dependencies: [
                "Sweep",
                "Sparkle",
                .product(name: "MediaRemoteAdapter", package: "mediaremote-adapter"),
            ],
            path: "Sources/Nativerate"
        ),
    ]
)
