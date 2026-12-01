// swift-tools-version:5.9
// The converterator command-line tool, for Linux (and Macs): `swift build -c release` makes
// .build/release/converterator. It's the shared code in Sources/Core plus Sources/CLI. The Mac app is built with
// build.sh instead, which adds its windows and menus (Sources/Mac).
import PackageDescription

let package = Package(
    name: "Converterator",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "converterator", targets: ["converterator"])],
    targets: [
        .executableTarget(name: "converterator", path: "Sources", exclude: ["Mac"], sources: ["Core", "CLI"]),
    ]
)
