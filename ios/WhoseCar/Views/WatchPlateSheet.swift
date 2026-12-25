// 「加入監控名單」表單。三個頁面共用（紀錄列、詳情頁、名單頁的新增），所以只做一次。
//
// 姓名與電話是這張表單存在的原因（D-10）：這支手機只負責記下「看到什麼車號」，
// 使用者真正要解決的是「那是誰的車、要怎麼聯絡」。所以車號在這裡是不能改的標題——
// 它是從一筆實拍紀錄帶出來的，改了就變成另一塊牌。
import SwiftUI
import WhoseCarKit

struct WatchPlateSheet: View {
    let plate: String
    /// 名單上已經有的那一筆：更新時預填，標題也跟著改口。
    let existing: WatchedPlate?
    let model: ScanViewModel
    /// 「先看這筆紀錄」。點列表的人有可能是想看細節，不是要加入名單——不能把他堵死在這裡。
    var onViewRecord: (() -> Void)?
    /// 存好之後讓叫它的頁面重讀一次，否則畫面上還是舊的聯絡人，使用者會以為沒存進去。
    var onChange: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var phone: String
    @State private var note: String
    @State private var error: String?

    init(plate: String, existing: WatchedPlate?, model: ScanViewModel,
         onViewRecord: (() -> Void)? = nil, onChange: (() -> Void)? = nil) {
        self.plate = plate
        self.existing = existing
        self.model = model
        self.onViewRecord = onViewRecord
        self.onChange = onChange
        _name = State(initialValue: existing?.name ?? "")
        _phone = State(initialValue: existing?.phone ?? "")
        _note = State(initialValue: existing?.note ?? "")
    }

    /// 表單專用的全寫路徑：留空的欄位就是清空（`ScanViewModel.saveWatch`）。
    private var isUpdate: Bool { existing != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("車號") {
                        Text(plate).font(.body.monospaced())
                    }
                    if let kind = PlateGrammar.layout(of: plate) {
                        LabeledContent("型別", value: kind.label)
                    }
                } footer: {
                    Text("之後掃到這個車號會發通知，紀錄上也會標出聯絡人。")
                }

                Section {
                    TextField("姓名，例：王小明（隔壁車位）", text: $name)
                        .textContentType(.name)
                        .accessibilityIdentifier("contactNameField")
                    TextField("電話，例：0912345678", text: $phone)
                        .keyboardType(.phonePad)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("contactPhoneField")
                } header: {
                    Text("聯絡人（可留空）")
                } footer: {
                    if let existing, let phone = existing.phone {
                        HStack {
                            Text("名單上原本存的是 \(phone)")
                            Spacer()
                            PhoneLink(phone: phone)
                        }
                    } else {
                        Text("留個能打的電話，之後要請人移車才不用靠運氣。")
                    }
                }

                Section("備註") {
                    TextField("車色、停車位置、常見時間…", text: $note, axis: .vertical)
                        .lineLimit(2...4)
                }

                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }

                if let onViewRecord {
                    Button("先看這筆紀錄", action: onViewRecord)
                }
            }
            .navigationTitle(isUpdate ? "更新聯絡人" : "加入監控名單？")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isUpdate ? "儲存" : "加入") { save() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier(isUpdate ? "saveWatchEntry" : "confirmAddWatch")
                }
            }
        }
    }

    private func save() {
        error = nil
        Task {
            let problem = await model.saveWatch(plate: plate, name: name, phone: phone, note: note)
            if let problem {
                error = problem
            } else {
                onChange?()
                dismiss()
            }
        }
    }
}

/// A phone number you can actually tap. Storing a phone "so we can reach the owner" only pays
/// off if the number turns into a call from the screen it is shown on.
struct PhoneLink: View {
    let phone: String

    var body: some View {
        if let url = dialURL {
            Link(destination: url) { Label(phone, systemImage: "phone") }
        } else {
            Text(phone)   // 不是可撥號的內容（例：只存了分機），起碼要看得到
        }
    }

    /// `tel:` only accepts digits and a leading `+`; the stored string is kept as typed
    /// (`0912-345-678` and `0912345678` are both normal), so the dial string is built here.
    private var dialURL: URL? {
        let digits = phone.filter { $0.isNumber }
        guard digits.count >= 8 else { return nil }
        let prefix = phone.trimmingCharacters(in: .whitespaces).hasPrefix("+") ? "+" : ""
        return URL(string: "tel:\(prefix)\(digits)")
    }
}
