// 監控車號名單（規格 §8.3，P0 #5）：車號 → 是否通知／靜默時段。
//
// The decision lives here, not in the app, for the same reason the grammar does: "should this
// have buzzed" is a rule over numbers and strings, and it has to be answerable with
// `swift test` instead of by waiting for a car to drive past with the phone in hand.
import Foundation

/// One row of the watched list.
public struct WatchedPlate: Equatable, Identifiable, Sendable {
    /// Canonical form with the hyphen (`ADF-1101`); `PlateStore.watch` normalizes before storing.
    public var plate: String
    /// Who owns the car.  Optional because a row is often created from a sighting first and
    /// filled in later, and the list must not refuse a plate just because nobody knows the name.
    public var name: String?
    /// Phone number for the note left on the windshield — the reason this list exists at all for
    /// most users ("誰的車" → 找得到人).  Stored exactly as typed, because Taiwanese numbers show up
    /// both as `0912345678` and `0912-345-678` and reformatting one is guessing.
    public var phone: String?
    public var note: String?
    /// Off = keep tracking sightings, just never notify.  The list is also the place a user
    /// bookmarks a plate, so removing the row would throw away the sighting filter too.
    public var notify: Bool
    /// Minutes from local midnight.  Both nil = no quiet period for this plate.
    public var quietStartMinute: Int?
    public var quietEndMinute: Int?
    public var created: Date

    public init(plate: String, name: String? = nil, phone: String? = nil, note: String? = nil,
                notify: Bool = true,
                quietStartMinute: Int? = nil, quietEndMinute: Int? = nil, created: Date = Date()) {
        self.plate = plate
        self.name = Self.trimmed(name)
        self.phone = Self.trimmed(phone)
        // 備註走同一條規則：一整串空白和「沒有備註」在介面上、資料庫裡、匯出檔裡都不該是兩件事。
        // 表單清空一個欄位送出來的就是空字串（或使用者多按了空白鍵），留著它會讓那列永遠刪不乾淨。
        self.note = Self.trimmed(note)
        self.notify = notify
        self.quietStartMinute = quietStartMinute
        self.quietEndMinute = quietEndMinute
        self.created = created
    }

    public var id: String { plate }

    /// 名單這一筆要給人讀的一行聯絡人（`姓名・電話・備註`）。掃描頁框上的第二行與紀錄頁
    /// 每一列用的是同一個字串——兩頁對同一台車講不同的話，使用者會有一頁是錯的。
    /// 三個欄位全空時回「已加入監控」：那一筆既然在名單上，行就不能是空白。
    public var contactSummary: String {
        let parts = [name, phone, note].compactMap { field -> String? in
            guard let field, !field.isEmpty else { return nil }
            return field
        }
        return parts.isEmpty ? "已加入監控" : parts.joined(separator: "・")
    }

    /// Empty strings become `nil` on the way in, so "cleared the field" and "never filled it in"
    /// cannot be two different things in the UI, the store, or the export.
    static func trimmed(_ text: String?) -> String? {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}

public enum WatchPolicy {
    /// Canonical storage/lookup form for a plate the user typed (`adf1101` → `ADF-1101`).
    /// `nil` when no P0 layout fits — a watched list must not accumulate typos, because the
    /// whole point of the row is to match a future read.
    public static func canonical(_ text: String) -> String? { PlateGrammar.canonical(text) }

    /// Minutes from local midnight for one instant, in the zone the user's phone shows.
    public static func minuteOfDay(of date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return max(0, min(24 * 60 - 1, (parts.hour ?? 0) * 60 + (parts.minute ?? 0)))
    }

    /// Whether `date` falls inside this plate's quiet window.
    ///
    /// A window that crosses midnight (`23:00–07:00`) is the common case at home, so it is
    /// matched by *wrapping*, not by requiring start < end.  `start == end` means all day:
    /// a UI that lets both wheels land on the same value should silence, not silently do
    /// nothing.  Half-specified windows are treated as no window — never guess a quiet period
    /// the user cannot see in the row.
    public static func isQuiet(_ entry: WatchedPlate, at date: Date,
                              timeZone: TimeZone = .autoupdatingCurrent) -> Bool {
        guard let start = entry.quietStartMinute, let end = entry.quietEndMinute else { return false }
        let minute = minuteOfDay(of: date, timeZone: timeZone)
        if start == end { return true }
        if start < end { return minute >= start && minute < end }
        return minute >= start || minute < end
    }

    /// The one question the scan loop asks: does this sighting ring a bell right now?
    public static func shouldNotify(_ entry: WatchedPlate?, plate: String, at date: Date,
                                   timeZone: TimeZone = .autoupdatingCurrent) -> Bool {
        guard let entry, entry.notify else { return false }
        guard let a = canonical(entry.plate), let b = canonical(plate) else { return false }
        guard a == b else { return false }
        return !isQuiet(entry, at: date, timeZone: timeZone)
    }

    /// Notification copy.  Split out so a test can assert the wording, and so the app never
    /// puts an untranslated `motorcycleNew` in front of the user.
    public static func notificationText(plate: String, kind: PlateKind?, address: String?,
                                       at date: Date, timeZone: TimeZone = .autoupdatingCurrent,
                                       name: String? = nil, phone: String? = nil)
        -> (title: String, body: String) {
        let formatter = DateFormatter()
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        let when = formatter.string(from: date)
        let place = (address?.isEmpty == false) ? address! : "地點待補"
        let kindText = kind.map { "（\($0.label)）" } ?? ""
        // 名單上存了聯絡人時，通知先講人是誰（D-10）：那條通知正是使用者要決定「要不要打過去」
        // 的瞬間，姓名與電話在地點後面就等於要再點進 app 才看得到。
        let contact = [name, phone].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " ")
        let body = contact.isEmpty ? "\(kindText)\(place) · \(when)"
                                   : "\(contact) · \(kindText)\(place) · \(when)"
        return ("看見 \(plate)", body)
    }
}

/// Why a sighting did or did not ring.  The list page prints this: a rule the user cannot see
/// is indistinguishable from a bug that eats their notifications.
public struct WatchDecision: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case notify
        /// Not on the list at all.
        case notWatched
        /// The global switch in Settings is off.
        case globallyOff
        /// On the list with notifications muted for this plate.
        case mutedByPlate
        /// Inside this plate's quiet window (minutes from local midnight).
        case quiet(start: Int, end: Int)
    }

    public var shouldNotify: Bool
    public var reason: Reason

    public init(shouldNotify: Bool, reason: Reason) {
        self.shouldNotify = shouldNotify
        self.reason = reason
    }

    public static func evaluate(entry: WatchedPlate?, plate: String, now: Date, enabled: Bool,
                               timeZone: TimeZone = .autoupdatingCurrent) -> WatchDecision {
        guard enabled else { return WatchDecision(shouldNotify: false, reason: .globallyOff) }
        guard let entry else { return WatchDecision(shouldNotify: false, reason: .notWatched) }
        guard entry.notify else { return WatchDecision(shouldNotify: false, reason: .mutedByPlate) }
        guard let a = WatchPolicy.canonical(entry.plate), let b = WatchPolicy.canonical(plate),
              a == b else { return WatchDecision(shouldNotify: false, reason: .notWatched) }
        if let start = entry.quietStartMinute, let end = entry.quietEndMinute,
           WatchPolicy.isQuiet(entry, at: now, timeZone: timeZone) {
            return WatchDecision(shouldNotify: false, reason: .quiet(start: start, end: end))
        }
        return WatchDecision(shouldNotify: true, reason: .notify)
    }
}
