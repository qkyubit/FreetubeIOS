// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "FreeTube",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        // xtool builds one app bundle from this library (see xtool.yml).
        .library(name: "FreeTube", targets: ["FreeTube"]),
    ],
    targets: [
        // YouTube/Invidious/RSS client. Foundation only, so it also builds and runs on Linux.
        .target(name: "YTCore", path: "Core/Sources/YTCore"),
        // Live network check: `swift run selfcheck [invidious-url]`
        .executableTarget(name: "selfcheck", dependencies: ["YTCore"], path: "Core/Sources/selfcheck"),
        // App/Player is the web player, built from Web/ with `npm run build`.
        .target(name: "FreeTube", dependencies: ["YTCore"], path: "App", resources: [.copy("Player")]),
    ],
    swiftLanguageModes: [.v5]
)
