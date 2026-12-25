// 「加入監控時間」這一個欄位必須穩定（2026-12-25 回饋第 1 條的另一半）。
//
// 介面上把兩個時間拆開之後，第二個時間本身也不能再動：名單列上的開關（通知、靜默時段）
// 每按一次都會重寫整列，如果 `created_ms` 被一起洗掉，「加入監控 21:10」就會變成「剛剛」，
// 那條拆開來的線等於沒拆。`PlateStore.watch` 的 `ON CONFLICT DO UPDATE` 刻意不含 created_ms，
// 這個測試就是為了讓它將來不會被「順手補一欄」改壞。
import Foundation
import Testing

@testable import WhoseCarKit

@Suite("加入監控的時間一旦寫入就不再變")
struct WatchCreatedStabilityTests {
    private let added = Date(timeIntervalSince1970: 1_798_000_000)

    @Test("改姓名電話、關掉通知，加入時間都還是原本那一刻")
    func editsKeepCreated() async throws {
        let store = try PlateStore(path: ":memory:")
        _ = try await store.watch(WatchedPlate(plate: "DL-7068", note: "門口那輛", created: added))

        // 他實際的順序：先記車號，之後才補姓名與電話。
        _ = try await store.watch(WatchedPlate(plate: "DL-7068", name: "陳里長", phone: "0912345678",
                                               note: "門口那輛", notify: false, created: Date()))
        let row = try #require(await store.watched(plate: "DL-7068"))
        #expect(row.name == "陳里長" && row.phone == "0912345678")
        #expect(row.notify == false, "開關要寫得動")
        #expect(abs(row.created.timeIntervalSince(added)) < 0.001,
                "加入時間被編輯動作改掉了：\(row.created) 原本 \(added)")

        // 名單整份讀回來時也一樣（介面顯示的是這一份）。
        let all = try await store.watched()
        #expect(all.first?.plate == "DL-7068")
        #expect(abs((all.first?.created ?? .distantFuture).timeIntervalSince(added)) < 0.001)
    }

    @Test("兩筆不同車號各自記住自己的加入時間")
    func distinctPlatesKeepOwnCreated() async throws {
        let store = try PlateStore(path: ":memory:")
        let earlier = added.addingTimeInterval(-3_600)
        _ = try await store.watch(WatchedPlate(plate: "ADF-1101", created: earlier))
        _ = try await store.watch(WatchedPlate(plate: "MQB-9003", created: added))
        let map = Dictionary(uniqueKeysWithValues: try await store.watched().map { ($0.plate, $0.created) })
        #expect(abs((map["ADF-1101"] ?? .distantFuture).timeIntervalSince(earlier)) < 0.001)
        #expect(abs((map["MQB-9003"] ?? .distantFuture).timeIntervalSince(added)) < 0.001)
    }
}
