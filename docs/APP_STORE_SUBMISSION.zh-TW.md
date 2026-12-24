# 誰的車 / Whose Car? — App Store 上架文件（草稿）

> 文件性質：上架準備草稿，不是 App Store Connect 送出紀錄。
> 依據：`docs/IOS_APP_SPEC.zh-TW.md` 第 14、12.3、10.2、9 節，`ios/README.md`，
> 以及 `ios/WhoseCar/Info.plist`。
> 以下所有 App Privacy、Export Compliance 與審核備註都屬於待 App Store Connect 確認的答案，
> 不是已送出的問卷或審核結果。

## 1. 商店識別與版本

### 1.1 共用識別

| 項目 | 目前專案值 | 說明 |
|---|---|---|
| Bundle ID | `com.kingwap99.whosecar` | 兩個商店共用同一個 App 識別碼 |
| MARKETING_VERSION | `0.1.0` | 對應 `CFBundleShortVersionString` |
| CURRENT_PROJECT_VERSION／Build | `1` | 對應 `CFBundleVersion`；這是目前專案值，不是上傳紀錄 |
| 支援環境 | iOS 18.0、arm64、iPhone only | 見 `ios/project.yml` |

## 2. 各商店主名、副標與關鍵字

### 2.1 主名與副標

以下長度以 Unicode 字元計；送審前仍要在 App Store Connect 的實際欄位再檢查。

| 商店 | 主名（30 字元內） | 副標（30 字元內） |
|---|---|---|
| 台灣 App Store | `誰的車 - 車牌辨識掃描`（12 字元） | `舉起來就讀出車號，完全離線`（13 字元） |
| 其他商店（以美國店為範例） | `Whose Car? - Plate Scanner`（26 字元） | `Offline plate scans on device`（29 字元） |

### 2.2 關鍵字

每組關鍵字都低於 100 字元；兩組都保留 `whose car`、`whos car`、`who's car`、
`who car`、`whoscar` 等拼法，避免只放正確拼法而漏掉使用者常見的錯字變體。

| 商店 | 關鍵字字串 | 字元數 |
|---|---|---|
| 台灣 App Store | `車牌,車號,辨識,掃描,找車,停車,誰的車,離線,whose car,whos car,who's car,who car,whoscar` | 69 |
| 其他商店（以美國店為範例） | `license plate,plate scanner,LPR,vehicle,who's car,whos car,whose car,who car,whoscar,誰的車` | 88 |

> 這些字串是 §14 的上架建議值，不是商店名稱可用性或關鍵字排名的保證。

## 3. 主分類與次分類

| 商店 | 主分類 | 次分類 | 備註 |
|---|---|---|---|
| 台灣 App Store | 工具程式 Utilities | 導航 Navigation（找車情境） | 次分類依 §14 建議，實際可用清單以 Connect 為準 |
| 其他商店（以美國店為範例） | Utilities | Navigation | 同樣以 Connect 的分類清單為準 |

## 4. App Privacy 問答（待 App Store Connect 確認，未送出）

### 4.1 資料流前提

- 核心掃描、Apple Vision OCR、SQLite 紀錄、JPEG 車牌裁切、監控名單與匯出都在本機完成；
  不上傳影像，也不把車號或位置送到 App 伺服器。
- 以「全離線核心功能、影像與位置只存本機」作為本次填報前提；沒有帳號、分析 SDK 或廣告追蹤。
- `Info.plist` 的 `NSCameraUsageDescription` 用途文字是：`需要相機才能在現場辨識車牌；影像只在本機處理，不會上傳。`
- `Info.plist` 的 `NSLocationWhenInUseUsageDescription` 用途文字是：`儲存目擊地點需要位置權限；離線時仍會記錄座標，上網後再補地址。`
- **實際網路行為仍要核對**：現有 `LocationService` 有 `CLGeocoder.reverseGeocodeLocation`
  的地址補查路徑。若實際 build 會在有網時將座標送給系統地理編碼服務，這必須納入 App Privacy
  問卷，不能只寫「完全不上網」。這份文件不替代 Connect 對實際資料流的確認。

### 4.2 建議填報的資料類別與連結狀態

| Connect 資料類別 | 本 App 的資料與用途 | 建議問答（待確認） |
|---|---|----|
| Location／Precise Location | 入庫時可記錄 `lat`、`lon`、`altitude`、`accuracy_m`，只留在本機；地址補查另見上方 | 若 Connect 將本機儲存視為收集，選 Data Collected、App Functionality、Data Not Linked to You、Not Used to Track You；若其規則將純本機儲存視為 Not Collected，以實際選項為準 |
| User Content／Other Data（車號、紀錄、JPEG 裁切、監控名單） | 使用者掃描或輸入的車號與相關本機紀錄，不上傳 | Data Not Linked to You、Not Used to Track You；不要因為本機儲存就省略這些資料 |
| Identifiers（若 Connect 將車號歸入此類） | 車號是使用者自行掃描或輸入的內容，不是廣告 ID 或裝置 ID | Data Not Linked to You、Not Used to Track You；實際類別以 Connect 的定義為準 |
| Usage Data／Diagnostics | 設定頁的 200 幀環形緩衝只保存本機延遲診斷，沒有分析上傳 | 若 Connect 判定為收集，選 Data Collected、App Functionality、Data Not Linked to You、Not Used to Track You；否則依其規則填 Not Collected |
| 其他類別（聯絡資訊、健康與健身、財務、聯絡人等） | 沒有相關資料流 | 建議 Data Not Collected；以 Connect 的實際類別清單為準 |

### 4.3 「Not Linked」與「Not Used」的說明

- **Not Linked**：這份草稿的意思是，車號、影像裁切、位置與本機診斷不與 Apple Account、
  使用者名稱、廣告 ID 或其他帳戶識別碼連結。它不代表資料不存在，也不自動等於 Data Not Collected。
- **Not Used to Track You（Not Used）**：不把這些資料用於廣告追蹤、資料經紀人，或跨 App／網站追蹤。
- 位置與車號仍可能構成個人資料；本機儲存不能拿來當作省略 privacy 標籤的理由。
- 追蹤問答建議填 No；Data Linked to You 與 Data Used to Track You 的最終答案，必須由
  App Store Connect 對實際 build 與資料流重新確認。

## 5. Review Notes（審核備註草稿）

### 5.1 如何操作

1. 安裝並開啟「誰的車」；本 App 不需要登入或建立帳號。
2. 第一次開啟時允許相機權限，進入掃描頁後將車牌放在取景框內。
3. 等自動鎖定，或按實體／畫面快門；鎖定後可到紀錄頁查看、修正、標星或匯出。
4. 到名單頁加入車號並開啟通知；到設定頁可按「要求通知權限」。
5. 第一次需要記錄位置時允許「使用 App 期間」定位；拒絕定位不影響其他掃描功能。
6. 以飛航模式檢查核心掃描與本機紀錄；地址補查若有網路行為，審核人員可依實際 build 檢查。

### 5.2 為何需要相機與定位權限

- **相機**：車牌辨識是本 App 的核心功能，必須讀取即時影像；影像只在本機處理，不會上傳。
- **定位**：使用者要記住「在哪裡看到這輛車」，因此入庫時可儲存座標；離線仍可記錄座標，
  有網路時才可能補地址。拒絕權限後，其他功能仍可使用。
- 上述用途文字與 `Info.plist` 一致；它們說明權限用途，不是權限已授予的證明。

### 5.3 出口合規答案

- `Info.plist` 設定 `ITSAppUsesNonExemptEncryption=false`。
- 建議答案：本 App 不使用非豁免加密，僅使用系統內建安全機制，依標準豁免處理。
- App Store Connect 的 Export Compliance 問卷仍以實際 Archive、加密功能與 Apple 指引為準；
  這份文件不是已送出的出口合規答案。

## 6. 尚未解決的上架阻塞項

| 阻塞項 | 現況與依據 | 對本次上架的影響 |
|---|---|---|
| TW Plate Sans 字型授權未確認 | §12.3 第 5 點：`TWPlateSans-Bold.ttf` 已列在 `UIAppFonts`，上游沒有可散佈的書面授權；README 也提醒非官方字型 | 本版直接阻擋。系統字型 fallback 不等於把已 bundle 的字型移除，授權結案前不能把這版送上 App Store |
| YOLOv9-t／CCT-XS 權重授權未確認 | §12.3：兩個權重的再散佈／商用條款仍未確認；ONNX 路徑目前回報 runtime unavailable | **P1 才擋**。若本次 Archive 不打包這些權重，需在 package 清單確認；不能把現行 P0 Vision 路徑當成授權已解決 |
| 真機基線未完成 | §10.2 的**對焦與噪訊**已有真機數據（2026-12-24，使用者三段手持錄影，見 `DEVICE_TEST_PLAN` §3 實測結果；據此改了 `minSharpness` 量測區域、框型帶寬、信心度門檻與近似車號去重）。**引擎延遲、解析度框校準、冷啟動、10 分鐘發熱仍無真機數據**；模擬器沒有相機 | 部分完成。可以宣示「在真實手持影片上讀到並入庫 `MQB-9003`／`BLB-1112`」，仍不能宣示完整真機 KPI |
| App Store 截圖未準備 | README 的 honest limits 明確記載截圖尚不存在，App icon 也尚未經設計審查 | 尚未準備上架素材，需在送審前補齊 |
| 隱私政策網址未準備 | 本文件沒有可填入的隱私政策 URL，且實際網路資料流仍待核對 | 尚未準備，需在 Connect 填寫並驗證網址可訪問 |

## 7. 送審前檢查

驗證順序：先確認 build 在 App Store Connect 變成 `VALID`，再決定是否送審。查 build：

```bash
tools/venv/bin/python tools/asc_api.py builds --app 6851511268
# 或直接看 processingState：
uv run --with cryptography python tools/asc_api.py builds --app 6851511268
```

## 8. TestFlight build 上傳 runbook（2026-12-24 已跑通三次）

```bash
# 1. 版號在 ios/project.yml：MARKETING_VERSION / CURRENT_PROJECT_VERSION
cd ios && xcodegen generate
# 2. archive（簽章參數必須一路帶到 export，否則會退回問密碼）
xcodebuild archive -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'generic/platform=iOS' -derivedDataPath .build/ddapp \
  -archivePath /tmp/WhoseCarSigned4.xcarchive -allowProvisioningUpdates \
  -authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_7GLNK98WQK.p8" \
  -authenticationKeyID 7GLNK98WQK \
  -authenticationKeyIssuerID 396f3843-71e1-4384-ae5f-fe4241336fcc
# 3. export＋上傳（ExportOptions.appstore.plist 的 destination=upload 會直接推給 ASC）
xcodebuild -exportArchive -archivePath /tmp/WhoseCarSigned4.xcarchive \
  -exportPath /tmp/whosecar_export4 -exportOptionsPlist ExportOptions.appstore.plist \
  -allowProvisioningUpdates <同上三個 authentication 參數>
```

三個會吃掉半天的地雷，都實際踩過：

1. **JWT 的簽章要是 raw R／S，不是 DER**。`.p8` 直接簽出來的 `ECDSA` 簽章是 DER 編碼，
   App Store Connect 會回 401 `Invalid JWT`；`tools/asc_api.py` 裡的 `_der_to_raw()` 就是為了這件事。
2. **`TARGETED_DEVICE_FAMILY` 會被 XcodeGen 蓋回 `1,2`**。放在專案層不夠，必須落在 target 的
   settings 裡（`ios/project.yml` 已留註解）；否則上傳上去的是一個同時聲稱支援 iPad 的 build，
   與規格 D-3（手持掃描、iPhone only）不一致。
3. **`devicectl device copy to` 會把資料夾攤平**。推測試影片進 App container 時，
   `probe/input.mov` 變成 container 裡的 `input.mov`；找不到檔案不等於沒推上去，
   `ProbeConfig` 因此同時接受兩種路徑。

送審前還要做（尚未完成，不要宣稱已就緒）：`TWPlateSans-Bold.ttf` 授權確認、商店截圖、
隱私政策 URL、App Privacy 問答（§4 尚未送出）、TestFlight 測試描述與聯絡 email。

- [ ] 取得 TW Plate Sans 的書面再散佈／商用授權，或完成可驗證的字型替換。
- [ ] 核對 Archive 的模型、字型與資源清單；確認 P1 權重不會因 P0 Vision 而被誤標為已解決。
- [ ] 記錄真機基線與通知送達驗收，並避免把模擬器結果當成真機證據。
- [ ] 在 Connect 完成並核對 App Store 截圖、隱私政策網址與 App Privacy 問答。
- [ ] 依實際 build 重新確認 Export Compliance 與 Review Notes。

