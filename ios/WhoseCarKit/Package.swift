// swift-tools-version:6.0
// Engine-agnostic core: plate grammar, confusion repair, confidence fusion, the
// vote/cooldown policy and the SQLite record store.  Kept as a local package so the
// rules that decide what counts as a plate can be tested on macOS with `swift test`,
// without booting a simulator.
import PackageDescription

let package = Package(
    name: "WhoseCarKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "WhoseCarKit", targets: ["WhoseCarKit"]),
        // `swift run vision-probe Tests/WhoseCarKitTests/Fixtures` prints what Apple Vision
        // really reads for every fixture; the accuracy numbers in spec §4 come from here.
        .executable(name: "vision-probe", targets: ["VisionProbe"])
    ],
    targets: [
        .target(name: "WhoseCarKit"),
        .executableTarget(name: "VisionProbe", dependencies: ["WhoseCarKit"]),
        .testTarget(name: "WhoseCarKitTests", dependencies: ["WhoseCarKit"],
                    resources: [.copy("Fixtures")])
    ]
)
