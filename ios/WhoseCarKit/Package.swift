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
        .executable(name: "vision-probe", targets: ["VisionProbe"]),
        // `swift run shot-ocr /tmp/shot.png` reads a screenshot back with the same OCR and
        // grammar the app uses — how the no-camera simulator builds get checked by eye.
        .executable(name: "shot-ocr", targets: ["ShotOCR"]),
        // `swift run feed-probe /tmp/feedp/src1.mov` replays a real recording through the whole
        // chain (OCR → grammar → box/size/focus gates → vote machine) and prints the gate that
        // rejected each frame.  This is how "完全無法偵測到車牌" gets answered with numbers.
        .executable(name: "feed-probe", targets: ["FeedProbe"])
    ],
    targets: [
        .target(name: "WhoseCarKit"),
        .executableTarget(name: "VisionProbe", dependencies: ["WhoseCarKit"]),
        .executableTarget(name: "ShotOCR", dependencies: ["WhoseCarKit"]),
        .executableTarget(name: "FeedProbe", dependencies: ["WhoseCarKit"]),
        .testTarget(name: "WhoseCarKitTests", dependencies: ["WhoseCarKit"],
                    resources: [.copy("Fixtures")])
    ]
)
