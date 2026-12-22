// Fixture 落點。XcodeGen 以 `buildPhase: resources` 拷贝目录时会把内容**摊平**到 test bundle
// 根目录（實測：`.xctest/00_carNew_ABC1234_380px_clean.jpg`，沒有 `Fixtures/` 子目錄），
// 所以找檔要同時接受「有子目錄」與「攤平」兩種佈局，不然測試会在換 Xcode 版本時莫名變紅。
import Foundation

enum FixtureBundle {
    private final class Marker {}

    static var bundle: Bundle { Bundle(for: Marker.self) }

    /// URL of one fixture, or a thrown error that says where we actually looked.
    static func url(_ file: String) throws -> URL {
        let fm = FileManager.default
        var roots: [URL] = []
        if let base = bundle.resourceURL { roots.append(base) }
        roots.append(bundle.bundleURL)
        for root in roots {
            for candidate in [root.appendingPathComponent(file),
                              root.appendingPathComponent("Fixtures").appendingPathComponent(file)] {
                if fm.fileExists(atPath: candidate.path) { return candidate }
            }
        }
        throw CocoaError(.fileReadNoSuchFile,
                         userInfo: [NSFilePathErrorKey: "\(file) not under \(roots.map(\.path))"])
    }

    /// The manifest next to the fixtures (same lookup rules).
    static func manifest<D: Decodable>(_ type: D.Type) throws -> D {
        try JSONDecoder().decode(D.self, from: Data(contentsOf: try url("manifest.json")))
    }
}
