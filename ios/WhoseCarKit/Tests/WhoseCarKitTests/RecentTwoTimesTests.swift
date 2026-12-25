// 「出現時間」與「加入監控時間」必須是兩個東西（2026-12-25 使用者回饋第 1 條）。
//
// 他看到的現象：把 DL-7068 加入監控之後，掃描頁「最近」那塊的時間也跟著變了。
// 真機收回來的資料庫給出答案——同一車號在他手機裡有 9 筆目擊（09:55→21:09），
// 而切到別的分頁時掃描還在跑，所以不斷有新的目擊列插進來；舊浮水印只有「剛剛」，
// 於是他沒有辦法把「又看到一次」和「我按了加入」分開。
// 這組測試釘的是**後果**：兩個時間來源不同、互不干擾，而且目擊時間一定要是時鐘時間。
import Foundation
import Testing

@testable import WhoseCarKit

@Suite("最近清單：目擊時間與加入監控時間分開")
struct RecentTwoTimesTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)   // 2026-12-25，固定時鐘

    private func sighting(_ plate: String, secondsAgo: Double, state: GeocodeState = .off,
                          address: String? = nil) -> PlateEvent {
        PlateEvent(timestamp: now.addingTimeInterval(-secondsAgo), plate: plate, plateRaw: plate,
                   geocodeState: state, address: address, engine: "vision-fast")
    }

    private func zone() -> TimeZone { .autoupdatingCurrent }

    @Test("同一車號的多筆目擊折成一行，時間取最新那一筆")
    func foldsRepeatedSightings() {
        // 真機實測就是這樣：DL-7068 有 9 筆，外掛一個誤讀成 HDL-7068 的變體。
        var events: [PlateEvent] = (0..<9).map { sighting("DL-7068", secondsAgo: Double($0) * 600) }
        events.append(sighting("HDL-7068", secondsAgo: 3_600))
        let entries = PlateCard.recentEntries(for: events, watched: [])
        #expect(entries.map(\.plate) == ["DL-7068", "HDL-7068"],
                "同一車號不該佔掉整個浮水印：\(entries.map(\.plate))")
        let dl = try! #require(entries.first)
        #expect(dl.sightings == 9, "9 筆目擊要折疊成 9，不是只顯示 1")
        #expect(dl.lastSeen == now, "折疊後要留最新那一筆的時間（secondsAgo=0 那筆）")
    }

    @Test("加入監控只寫第二個時間，一點都不會動到目擊時間")
    func watchTimeIsIndependent() {
        let events = [sighting("DL-7068", secondsAgo: 45), sighting("DL-7068", secondsAgo: 900)]
        let before = PlateCard.recentEntries(for: events, watched: [])
        // 他今晚的動作順序：掃到 → 過幾秒才按加入。`created` 當然是「現在」。
        let after = PlateCard.recentEntries(for: events,
                                            watched: [WatchedPlate(plate: "DL-7068", created: now)])
        #expect(before.map(\.lastSeen) == after.map(\.lastSeen),
                "按了加入監控之後目擊時間竟然變了：\(before.map(\.lastSeen)) → \(after.map(\.lastSeen))")
        #expect(before.first?.sightings == after.first?.sightings)
        #expect(before.first?.watchAdded == nil, "還沒加入不該有加入時間")
        #expect(after.first?.watchAdded == now)
    }

    @Test("目擊那一行一定有absolute時間，相對措辭只能當輔助")
    func sightingLineCarriesClock() {
        let entry = PlateCard.recentEntries(for: [sighting("ADF-1101", secondsAgo: 20)],
                                            watched: []).first!
        let line = PlateCard.sightingText(entry, now: now, timeZone: zone())
        #expect(line.hasPrefix("ADF-1101"))
        #expect(line.contains("：") == false)
        let clock = PlateCard.clock(entry.lastSeen, now: now, timeZone: zone())
        #expect(line.contains(clock), "同一行要能看到時計：\(line)")
        #expect(clock.contains(":") && clock.count >= 5, "同一天要顯示到秒：\(clock)")
        #expect(line.contains("（剛剛）"), "相對時間留著當輔助：\(line)")
        // 只有「剛剛」是可以被他讀成「時間自己跳了」的那種寫法，不準再單獨出現。
        #expect(line != "ADF-1101　剛剛")
    }

    @Test("折疊次數會講出來，才不會以為只看到一次")
    func foldCountIsSpoken() {
        let entry = PlateCard.recentEntries(for: (0..<3).map { sighting("MQB-9003", secondsAgo: Double($0) * 30) },
                                            watched: []).first!
        let line = PlateCard.sightingText(entry, now: now, timeZone: zone())
        #expect(entry.sightings == 3)
        #expect(line.contains("看到 3 次"), "折疊要講次數：\(line)")
        let once = PlateCard.recentEntries(for: [sighting("MQB-9003", secondsAgo: 30)], watched: []).first!
        #expect(!PlateCard.sightingText(once, now: now).contains("次"))
    }

    @Test("第二行只在名單上時出現，寫的是加入時間")
    func watchLineOnlyWhenWatched() {
        let events = [sighting("ADF-1101", secondsAgo: 60)]
        let added = now.addingTimeInterval(-30)
        let entry = PlateCard.recentEntries(for: events,
                                            watched: [WatchedPlate(plate: "ADF-1101", created: added)]).first!
        let text = try! #require(PlateCard.watchText(entry, timeZone: zone()))
        #expect(text.contains("已監控"))
        #expect(text.contains(PlateCard.clock(added, now: now).prefix(5)))  // HH:mm
        #expect(text.contains("加入"))
        let free = PlateCard.recentEntries(for: events, watched: []).first!
        #expect(PlateCard.watchText(free) == nil, "不在名單上不要畫第二行")
    }

    @Test("跨日的加入時間要補日期，不能只留時分")
    func watchLineSpansDays() {
        let entry = RecentEntry(plate: "ADF-1101", lastSeen: now,
                                watchAdded: now.addingTimeInterval(-3 * 86_400))
        let text = try! #require(PlateCard.watchText(entry, timeZone: zone()))
        #expect(text.contains("/"), "跨日要看得出是哪天加入：\(text)")
    }

    @Test("折疊後的地點後綴取自最新那一筆")
    func suffixFollowsNewestRow() {
        let events = [sighting("ADF-1101", secondsAgo: 5, state: .pending),
                      sighting("ADF-1101", secondsAgo: 600, state: .resolved,
                               address: "台北市中正區重慶南路一段")]
        let entry = PlateCard.recentEntries(for: events, watched: []).first!
        #expect(entry.placeSuffix == "・地點待補", "最新那筆還在補地址：\(entry.placeSuffix)")
        #expect(PlateCard.sightingText(entry, now: now).contains("地點待補"))
    }

    @Test("空紀錄回空清單，浮水印整塊不畫")
    func emptyStaysEmpty() {
        #expect(PlateCard.recentEntries(for: [], watched: []).isEmpty)
        #expect(PlateCard.recentEntries(for: [sighting("ADF-1101", secondsAgo: 5)],
                                        watched: [], limit: 0).isEmpty)
    }
}
