# 誰的車 / Whose Car? — 真機測試計畫（可重跑）

> **證據警告：以下都是待執行的真機程序，目前沒有真機數據。**
> 模擬器沒有相機，因此對焦距離、真實噪訊、`.fast`／`.accurate` 的真機延遲、
> 4K／1080p 框校準、冷啟動與連掃發熱等項目目前都沒有證據。
> 現有 fixture 是合成渲染，模擬器測試全綠也不代表拿在手裡的相機、對焦或散熱已驗證。
>
> 依據：`docs/IOS_APP_SPEC.zh-TW.md` 第 9、10.2 節，以及 `ios/README.md` 的 honest limits。

## 1. 共通執行與記錄規則

### 1.1 測試環境

- 實機矩陣先用 iPhone 13／15 Pro／SE3（或 XS），並記下實際晶片、iOS 小版本與建置版本；
  不要只用一台手機代表所有裝置。
- 使用真實車牌與人工標注的 ground truth；合成 fixture 只能做回歸，不能當真機準確率證據。
- 每次執行都建立 run ID，並保留本機測試紀錄；不要把測試影像或車號上傳。
- 每個數字都要附上 device、iOS、Build、engine level、解析度、FPS、光線與時間戳；
  無法量測的欄位標 `N/A`，不要填成 `0`。

### 1.2 共通欄位

| 欄位 | 要記錄的內容 |
|---|---|
| 裝置與建置 | 機型、UDID 或測試裝置名稱、iOS 版本、`0.1.0 (1)`、Debug／Release |
| 取像設定 | 實際 pixel buffer 或 JPEG 寬高、session preset、`scanFPS`、`preferredFPS` |
| 引擎設定 | `.fast`／`.accurate`、Vision 可用語言清單、模型版本 |
| 閘門設定 | `minSharpness`、`minPlateWidthPx`、`comfortablePlateWidthPx`、vote window、cooldown |
| 場景 | 車牌型別、ground truth、距離、光線、天氣、是否開手電筒、網路／飛航模式 |
| 時間 | 使用單調時間（例如 `systemUptime`）量 first-fix 與各階段延遲；溫度紀錄另附 wall clock |

### 1.3 可重跑的既有模擬器回歸

以下命令只用來重跑現有模擬器測試，**不是真機證據**：

```sh
cd ios
xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/dd test
```

真機手動程序請使用 Xcode 的實機 destination；不要把 simulator destination 的結果抄進真機欄位。

## 2. 對焦距離曲線

### 重跑方法

1. 在固定光線與固定車牌下，用尺量從**鏡頭**到車牌中心的距離；建議涵蓋 10、15、20、25、30、
   40、50、60、80、100 公分，並加入實機最近可對焦距離前後的密集點。
2. 每個距離至少重複 10 次，汽車與機車分開統計；每一輪記下 raw OCR、文法修補後的車號與是否入庫。
   避免同車號 30 秒 cooldown 干擾，使用不同車牌或在測試環境重設狀態。
3. 從舉起手機到自動鎖定記 first-fix；同時記下 `太近`／`剛好`／`太遠` 等提示出現的距離。
4. 最近可用距離不能只取一次成功：以該機型與光線下連續 3 次都正確入庫的最小距離為判讀點，
   並保留失敗次數供審查。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| 實際距離 | 公分，量鏡頭到車牌中心 |
| 車牌寬度 | source-frame pixels，以及佔畫面寬的百分比 |
| 清晰度 | 車牌區域的 normalized sharpness；p50、p05、最大值 |
| 正確率 | 整牌完全一致率＝正確入庫次數／有效嘗試次數 |
| first-fix |舉機到鎖定毫秒；每距離記 p50、p95、最大值與樣本數 |
| 框與提示 | `minPlateWidthPx` 是否擋住、`tooFar`／失焦提示次數 |
| 失敗原因 | 太近、太遠、失焦、無框、OCR 錯字、cooldown 分開計數 |

### 對照 KPI

- first-fix 目標為 **p95 ≤ 1.5 秒**；良好光線整牌完全一致率目標 **≥ 95%**。
- 夜間／雨天目標 **≥ 85%**，機車良好光線 **≥ 85%**、夜間 **≥ 70%**；這些都要由真實資料集計算。
- 目前沒有真機距離曲線，不能用合成 fixture 的清晰度分數替代。

## 3. `minSharpness = 0.15` 在真實噪訊下的表現

### 重跑方法

1. 先以目前預設 `0.15` 跑一組基線；再在測試專案中參數化掃描 `0.05、0.10、0.15、0.20、0.25、0.30`，
   不改生產預設。現版 `AppSettings.lockPolicy` 是固定 `0.15`，若沒有測試注入點，只標基線，
   不宣稱已完成 threshold sweep。
2. 使用真實相機幀，覆蓋日間、夜間、逆光、雨天、髒污與不同距離；每種場景至少 30 幀，
   並人工標注車牌框與 ground truth。保留清晰、失焦與手震的配對樣本。
3. 清晰度只量**車牌區域**，不要用整張畫面；同時記下 Laplacian variance 與
   `1 - exp(-variance / 3000)` 的 normalized score。每幀最多量 8 個候選框，記下實際量測框數。
4. 對每個 threshold 計算正確車牌被接受的比例、非車牌或模糊幀被入庫的比例，以及修補後的整牌正確率。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| threshold | 每次實際使用的 `minSharpness` |
| 清晰度分佈 | 每種場景的 p50、p95、p05，以及 accepted／rejected 兩組 |
| 真接受率 | 正確車牌且通過 threshold 的幀數／真實車牌幀數 |
| 誤入庫率 | 非車牌或模糊幀造成的錯誤入庫數／該組幀數 |
| 整牌正確率 | 修補與投票後完全一致的車號數／有效嘗試數 |
| first-fix | 每個 threshold 的 p50、p95 與樣本數 |
| 誤報壓力測試 | 路邊空景 200 幀，加上招牌／廣告車貼圖掃 5 分鐘的誤入庫筆數 |

### 對照 KPI

- 誤報／誤入庫目標 **≤ 2%**；單格準確率目標 **≥ 99.5%**。
- `0.15` 是從合成圖得到的 tuning 值，不是真機物理常數；真機結果可能需要依亮度分級。

### 實測結果（2026-12-24：使用者自主手持錄影，iPhone 13 Pro）

這是本節第一次有真機資料。素材是使用者的三段真實錄影 `IMG_8335/8336/8337.MOV`
（1920x1080@30、2.3–2.7 秒）。重跑方式：

```bash
# 以相機交付的方式重建幀（不套用容器旋轉、縮到 1280x720）
ffmpeg -y -noautorotate -i IMG_8335.MOV -vf scale=1280:720 -an -c:v libx264 -crf 18 src8335.mov
cd ios/WhoseCarKit && swift build -c release --product feed-probe
.build/release/feed-probe /tmp/feedp/src8335.mov          # 不帶參數＝現行出廠閘門
.build/release/feed-probe /tmp/feedp/src8335.mov --min-sharpness 0.06 --aspect-tol 0.55 \
    --sharp-source tight --min-conf 0.60                   # 掃描用
```

`feed-probe` 跑的是 App 同一套 `VisionOCR`／`PlateReader`／`BoxCalibration`／
`SharpnessEstimator`／`LockStateMachine`，不帶參數時所有預設直接讀 `ScanTuning` 與
`PlateBoxFilter`，所以這裡的結論等同於在手機上跑。

| 影片 | 幀數 | 文法接受 | 車牌寬 (px) | 現行閘門結果 | 阻擋原因（現行） | 修正後 |
|---|---|---|---|---|---|---|
| 8335（定住、清楚） | 69 | 19 | 291–300 | **入庫 1：MQB-9003** | — | 僅 MQB-9003（先曾多鎖 HQB-9003） |
| 8336（近距離、手震） | 82 | 50（全部 `BLB-1112`） | 338–782 | **入庫 0** | 對焦閘門殺 58 幀、框型閘門殺 87 框 | **入庫 1：BLB-1112**、抑制 22 |
| 8337（嚴重糊掉） | 71 | **0** | — | 入庫 0（正確，不該入庫） | 讀不到可用文字；只有 3 個框能量到清晰度，min 0.008 | 入庫 0 |

三個結論，都有上面的數字支撐：

1. **清晰度量錯 rectangle**，不只閘門值錯。用校準後的車牌框量，8336 的車牌是 p50 **0.104**
   （max 0.190）；改用 Vision 自己的文字框量，同一批幀是 p50 **0.228**（max 0.384）。
   校準把高度除以 0.42，近距離時多出來的面積是保險桿與背景，量到的不是「字看不看得清楚」。
2. **信心度公式在手持情境下根本到不了 0.65**。Vision 路徑的 OCR 權重是 0，所以
   `fused = (0.75·grammar + 0.25·agreement) × (1 − blurPenaltyScale·(1 − sharpness))`；
   以舊的 `0.5`/`0.65` 解起來要 **sharpness ≥ 0.30**，而實拍 p50 只有 0.228。
   這就是「明明讀對了 50 次卻完全都不入庫」的數學原因（40 幀回報 lowConfidence）。
3. **框型校正只在遠距離成立**。8336 的車牌框經 `.visionFast` 校準後長寬比只剩目標值的
   0.56–0.67（±25% 的帶寬是 0.75–1.25），87 個框全被當成「不像車牌」；而那些框其實就是車牌。

代價也記錄下來：放寬後 8335 一度鎖出 `MQB-9003` **與** `HQB-9003` 兩筆（一幀把 `M` 讀成 `H`）。
票桶改成「同距 1 以內共用、多數決決定車號」之後仍會鎖兩筆，因為單連結聚類會鏈式漂移
（`MQB-9003` → `HAB-9003` 距 2 自開一桶 → `HQB-9003` 距 HAB 只有 1，湊滿兩票）。
最後在「落鎖前再和冷卻期內已入庫的車號比一次」才擋住，驗證為只剩一筆 `MQB-9003`。
權衡寫在程式註解與規格：30 秒內車號只差一個字的**兩台不同車**會被當成同一台；
`mergeDistance = 0` 可整個關閉。

仍屬未測：夜間、逆光、雨天、髒污；以及「依車牌寬度調整高度校正比」這個真正的修法
（目前只有遠／近兩種樣態的資料，先放寬帶寬撐住）。

## 4. `.fast` vs `.accurate` 延遲

### 重跑方法

1. 在同一台實機、同一批真實幀、相同解析度與 FPS 下，分別切換 `.fast` 與 `.accurate`；
   冷啟動與暖機分開記錄，避免把第一次 Vision 呼叫混進穩態延遲。
2. 每組跑固定的 200 幀序列，從設定頁診斷區讀取 `detectMs`、`focusMs`、`totalMs` 的 p50／p95；
   同時記下掉幀數、空結果連續幀數與最慢一幀。
3. 同一組地點重複掃描，記 first-fix p95 與修補後整牌正確率；再記下 Vision 實際支援的語言清單，
   特別檢查 `.fast` 是否仍沒有中文標示行。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| engine call | `detectMs` 的 p50、p95、最大值與樣本數 |
| 對焦量測 | `focusMs` 的 p50、p95；記下每幀量測框數 |
| 整幀管線 | `totalMs` 的 p50、p95、最大值 |
| 掉幀與靜默 | 掉幀數、空結果連續幀數、最慢幀與 OS 錯誤 |
| 使用者感受 | first-fix p95、正確率、語言清單與中文標示行是否出現 |

### 對照 KPI 與量測限制

- iPhone 13 的偵測目標 **p95 ≤ 60 ms**、OCR 目標 **p95 ≤ 40 ms**，first-fix **p95 ≤ 1.5 s**。
- 現版 `StageTiming` 有 `detectMs`、`focusMs`、`totalMs`，沒有獨立的 `ocrMs`；
  若要驗證 OCR ≤ 40 ms，必須另加測試專案的 stage timestamp 或用 Instruments 量測，
  不能把整個 `detectMs` 直接標成 OCR。
- 模擬器的 `.accurate` 約 591 ms 只是 simulator 參考，不能代表 A14／A17／ANE 的真機結果。

## 5. 4K／1080p 框校準

### 現況與重跑方法

- 現版連續偵測的 `CameraService` preset 是 `.hd1280x720`；手動快門才使用全解析 JPEG。
  因此先測手動快門的實際全解析路徑；若要測連續 1080p／4K，需要有可重現的測試建置或設定入口，
  不得假設設定頁已支援。
- 在 1280×720、1920×1080，以及實機支援的最大 photo dimensions（可能不是標準 4K）下，
  對同一車牌取同位置樣本；記下實際寬高，不要只寫「4K」。
- 對 `.fast` 與 `.accurate` 分別記下 raw Vision text-line box、經 `BoxCalibration` 還原的 plate rect，
  並與人工標注框計算 IoU。手動快門仍要測整張圖 OCR，不要預設裁切會變好。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| 實際解析度 | pixel buffer／JPEG 的寬×高，以及與 1280×720 的縮放比 |
| Raw box | text-line 的 `x、y、width、height` pixels 與 normalized coordinates |
| Calibrated plate rect | 還原後的寬高、中心位置與長寬比；目標車牌長寬比為 2.37 |
| 校準常數 | `.fast` 目前 `widthRatio=0.66`、`heightRatio=0.42`；`.accurate` 為 `0.70／0.46`，僅作對照 |
| 幾何品質 | 與人工框的 IoU、aspect error、被 `minWidthPx`／aspect gate 擋下的比例 |
| 結果 | 修補後正確率、crop 是否完整、first-fix 與每階段延遲 |

### 判讀規則

- 現有 `minPlateWidthPx=120`、`comfortablePlateWidthPx=260` 是按 1280×720 校準的；
  **不能直接共用到 1080p 或 4K**。要為每個解析度與引擎重新記錄常數。
- 每個解析度／引擎組都要有樣本數與誤擋率；沒有真機幾何資料時，這一項維持無證據。

## 6. 冷啟動

### 重跑方法

1. 分別測「重新開機後的冷啟動」與「force-quit 後的冷啟動」，每種至少 10 次；
   固定車牌、距離與光線，`.fast`／`.accurate` 分開跑。
2. 用單調時間戳分開量三段：app process 到第一個 camera frame、第一個 frame 到第一次 Vision 結果，
   以及舉機到第一個正確鎖定。記下是否有暖機幀，不要假設已有 warm-up。
3. 每次記下第一個結果是否為空、engine health 的 empty streak，以及第一次鎖定是否受到 700 ms
   vote window 或 cooldown 影響。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| app 到 preview | process start 到第一個 camera frame 的毫秒數 |
| first Vision call | 第一個 frame 到第一次 OCR 結果的毫秒數 |
| first-fix | 舉機到第一個正確鎖定的毫秒數；記 p50、p95、最大值 |
| 冷啟動失敗 | 空結果次數、OS 錯誤、超過 vote window 的次數 |

### 對照與限制

- first-fix 目標仍是 **p95 ≤ 1.5 s**；模擬器約 500 ms 的第一次 Vision 呼叫只是參考，
  不能當成實機冷啟動數據。
- 若第一次 Vision 呼叫過長，要記下是否與 700 ms vote window 重疊，再決定暖機或調整窗口。

## 7. 連掃 10 分鐘：溫度與降頻

### 重跑方法

1. 在前台、螢幕開啟的實機上連續掃 **600 秒**；記下實際 `scanFPS`／`preferredFPS`（預設
   `scanFPS=8.0`，相機 cap 可達 15），並以同一場景維持取像條件。
2. 每 5 秒記一次：表面溫度、環境溫度、電量、實際 delivered FPS、掉幀數，以及 CPU／GPU／ANE
   利用率（若工具能量）。溫度用固定位置的紅外線測溫儀，並記下量測點與 instrument。
3. 在開始、中段、結束各讀一次診斷區的 200 幀 p50／p95；另記 first-fix 與 thermal throttling
   開始時間。電池從未充電狀態開始，記下起訖電量與是否啟用低電源模式。

### 要記錄的數字

| 數字 | 單位／計算方式 |
|---|---|
| 溫度曲線 | 每 5 秒的表面 °C、環境 °C、最高溫與達最高溫時間 |
| 實際 FPS | 每 10 秒 delivered frames／秒，以及整段 p50、最小值 |
| 降速 | `(基線 FPS - 最低 FPS) / 基線 FPS × 100%`；另記 `totalMs p95` 增加百分比 |
| 掉幀與靜默 | 總掉幀數、最長空結果連續幀數、最慢幀 |
| 延遲 | 開始／中段／結束的 `detectMs`、`focusMs`、`totalMs` p50／p95 |
| 電量與熱狀態 | 起訖電量 %、耗電 %、低電源模式、throttling 開始秒數與持續時間 |

### 對照 KPI

- 連掃 10 分鐘的降速目標 **≤ 20%**、耗電目標 **≤ 8%**；兩個指標都要保留原始曲線，
  不可用平均 FPS 掩蓋中段 throttling。
- 目前沒有實機溫度、降頻或耗電證據；模擬器不能驗證這一項。

## 8. 通知送達驗收：目前現況與重跑順序

### 8.1 之前為什麼會跳過，以及現在的實際狀態

- 模擬器上 `UNAuthorizationStatus` 目前處於 `notDetermined`／`denied`（依先前是否按過允許而定）。
- `simctl privacy` 不支援 `notifications`，不能用它預先授權通知。
- `NotificationDeliveryAuthorizedTests.requireAuthorized()` 只接受 `.authorized` 或 `.provisional`；
  其他狀態會拋 `XCTSkip`。因此**送達清單回讀測試**與 pending dedupe 測試目前都不會真的執行，
  `XCTSkip` 不是通過，也不是送達驗收完成。

**2026-12-25 更新（跟著 第 1.3 節那輪全量模擬器回歸一起跑的）**：走過一次 8.2 的 UI 流程並按了「允許」之後，
`iPhone 17` 模擬器（iOS 27.3）上的送達測試**真的執行了，不是 skip**：

```
Test Case '-[WhoseCarTests.NotificationDeliveryAuthorizedTests testDeliveredNotificationsContainTheSighting]' passed (0.046 seconds).
Test Case '-[WhoseCarTests.NotificationDeliveryAuthorizedTests testSecondSightingReplacesTheEarlierRequest]' passed (0.015 seconds).
```

所以 8.1 前面那條「目前會跳過」只對**沒按過允許的新模擬器／砍掉重裝之後**成立。
判定要看的仍是 raw value 與回讀到的 identifier/title，不是「它綠了」。

> v0.9 之後**命中提示不再只靠系統通知**：掃描頁頂部由 App 自己畫 `WatchHitBanner`
> （identifier `watchHitBanner`，標題與通知同一句話「看見 ADF-1101」），系統通知變成加分管道。
> 使用者關掉通知時，`NotificationService.deliveryBlockedReason` 會把原因寫進狀態列
> （「已存入紀錄；通知被系統關掉了…到 設定 → 通知 打開」），不能讓它靜默。
> 這一條在真機上的前景 banner／聲音尚未驗過（§10.5）。

### 8.2 先取得權限

**先跑一次 UI 測試讓系統跳出權限對話並按允許，之後送達測試才會真的執行。**

```sh
cd ios
xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/dd \
  -only-testing:WhoseCarUITests/SmokeTests/testWatchedPlateHitShowsBanner test
```

這個 UI 測試會帶 `-WhoseCarSimulateHit adf1101` 與延遲參數啟動 App；App 的 bootstrap 會請求
通知權限，測試也會處理 Springboard 的系統對話。請在對話中按「允許」。若對話沒出現，可到設定頁
按「要求通知權限」後再試；不要把 `simctl privacy` 當成可行的 notifications 授權方式。

### 8.3 權限取得後重跑送達測試

```sh
cd ios
xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/dd \
  -only-testing:WhoseCarTests/NotificationDeliveryAuthorizedTests test
```

這一組包含：

- `testDeliveredNotificationsContainTheSighting`：呼叫實際 `deliver` 後，輪詢
  `deliveredNotifications()` 最多 20 次、每次間隔 400 ms（約 8 秒）；記下 authorization raw
  value、找到的 identifier `ADF-1101`、title `看見 ADF-1101`、`userInfo["plate"]` 與耗時。
- `testSecondSightingReplacesTheEarlierRequest`：用 3600 秒 trigger 重複相同 identifier，
  記下 pending count 必須為 1，以及留下的 title 必須是最新的 `第二次`。

若仍然 `XCTSkip`，先記下實際 `UNAuthorizationStatus` 與系統對話狀態，不要改成 pass。
模擬器的 delivered list 只能證明系統佇列的行為；實機還要另外確認前景 banner、聲音與通知中心，
才算完成使用者看到通知的驗收。

### 8.4 橫幅是自己畫的，所以可以直接用 UI 測試驗

```sh
cd ios
xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 17' \
  -derivedDataPath .build/ddsim \
  -only-testing:WhoseCarUITests/SmokeTests/testWatchedPlateHitShowsBanner test
```

它帶 `-WhoseCarSimulateHit adf1101 -WhoseCarSimulateHitDelay 8` 啟動，等 8 秒才出現橫幅。
**這個測試曾經長期是假的綠**：`.task` 掛在 `ProgressView`（啟動畫面）上，
`model = started` 之後那個 view 消失、SwiftUI 就把 task 取消，`Task.sleep` 立刻拋
`CancellationError`，於是「8 秒延遲」變成 0 秒。修法是把 `.task` 移到不會消失的 `Group` 層，
並加 `guard model == nil else { return }`。重跑時若橫幅在 8 秒之前就出現，就是這個 bug 回來了。

## 9. KPI 對照表（真機數字尚未填入）

| 項目 | §9 目標 | 本計畫的證據欄位 |
|---|---|---|
| 汽車整牌完全一致率，良好光線 | ≥ 95% | 固定真實測試集的正確入庫率 |
| 汽車整牌完全一致率，夜間／雨天 | ≥ 85% | 同一固定集，依場景分組 |
| 機車整牌完全一致率 | 良好 ≥ 85%；夜間 ≥ 70% | 機車子集單獨統計 |
| 單格準確率 | ≥ 99.5% | 逐字符與 ground truth 比對 |
| 誤報／誤入庫 | ≤ 2% | 空景 200 幀＋招牌／廣告車貼圖掃 5 分鐘 |
| first-fix | p95 ≤ 1.5 s | 單調時間戳，各距離與引擎分組 |
| 單幀延遲 | 偵測 p95 ≤ 60 ms；OCR p95 ≤ 40 ms（iPhone 13） | 診斷區＋必要的 stage timestamp |
| 連掃 10 分鐘 | 降速 ≤ 20%；耗電 ≤ 8% | 600 秒 FPS、延遲與電量曲線 |
| 離線可用 | 開機到識別全程不需網路 | 飛航模式下的完整掃描紀錄 |
| 定位記錄 | 飛航模式仍可寫座標；地址可留空且不崩潰 | 本機 SQLite 欄位與 UI 三種狀態 |
| App 體積 | < 60 MB | Archive 報表，不是模擬器掃描結果 |

> 目前所有真機 KPI 欄位都仍是待填；既有 Kit／模擬器測試只能作為回歸參考。


## 10. Runbook：用使用者自己的手機截圖驗「框畫在哪裡」（2026-12-25）

這一節是 §4.7「文字框的比例怪怪的、位置要放哪」的**可重跑流程**。它不需要 Xcode，
也不需要把 App 改成除錯版；任何一張手機掃描頁截圖都能當輸入。

### 10.1 把手機上的截圖抓到 Mac

iPhone 用線連 Mac（僅無線配對時 `pymobiledevice3` 會回報 usbmux no device），先確認識別碼：

```sh
export PYMOBILEDEVICE3_UDID=00008110-001845A81E3A201E
pymobiledevice3 apps list >/dev/null 2>&1 && echo usb ok
pymobiledevice3 afc ls /DCIM | tail              # 通常資料夾是 108APPLE
pymobiledevice3 afc ls /DCIM/108APPLE | grep PNG
mkdir -p /tmp/wc_shots
pymobiledevice3 afc pull /DCIM/108APPLE/IMG_8339.PNG /tmp/wc_shots/
```

**注意 iOS 的重新命名**：從手機「分享／儲存到檔案」匯出的檔案會變成 `IMG_8339(1).PNG`，
那個 `(1)` 只是避免覆蓋的後綴，**內容與 DCIM 裡的 `IMG_8339.PNG` 是同一張**。
所以比對時用大小與解析度（本 App 的截圖是 1170×2532）認檔，不要用檔名。

### 10.2 量「畫出來的框」而不是看感覺

`tools/measure_overlay_boxes.py` 對 `.yellow/.green/.orange` 三個系統色做色彩閾值＋4 連通區，
輸出每個框的 `(x, y, w, h)` 與長寬比：

```sh
tools/venv/bin/python tools/measure_overlay_boxes.py /tmp/wc_shots/IMG_833{8,9,40}.PNG
```

判定標準是死的：台灣汽車牌 30cm×12.7cm ＝ **2.37:1**。量出來若是 **0.2–0.3**，
代表框是直式文字條（不是車牌）；若是 1.9–2.4，代表框的形狀對了。

### 10.3 量「車牌真正在哪裡」，跟框對照

同一張截圖丟 Kit 的 `shot-ocr`（`swift run shot-ocr <png>`），它回傳 OCR 字串與 rect。
比對兩件事，不要混在一起講：

- **比例**：框的 w/h 對 2.37。
- **位置**：框中心減車牌中心的像素差。

本輪實測（`IMG_8339.PNG`，1170×2532）：車牌 `DL-7068` rect=(426,918) 190×92；
黃框 (87,1084) 150×568，中心差 **(−359, +406) px**，標註被折成 `DL`／`7068` 兩行。
「字讀對、框畫在別處」就是這樣被抓出來的。

若要從截圖反推相機座標（疊層是 aspect-fill 縮放的），腳本有對應旗標：
`--frame WxH`（相機幀尺寸）、`--view-px W x H`（取景層邏輯點）、`--scale`、`--offset-px X Y`。
先前就是靠這組反推發現 `OverlayBoxesView` 的 `GeometryReader` 少了 `.ignoresSafeArea()`，
量到 390×760 而取景層是 390×844，框整體偏小 **7.8%** 並下移一個導航列。

### 10.4 新疊層（build 5）之後要再驗的兩件事

1. **框高度封頂**：`BoxCalibration.plateRect(from:)` 之後，任何框的 h 都不得超過 `w / 2.37`。
   驗法：開「顯示所有文字框」截圖 → 10.2 那串應該一筆都不剩（因為它畫的是 Vision 原始框），
   關掉之後剩下的框長寬比要落在 1.9–2.4。
2. **標註位置**：標註必須在框上方且左緣對齊、單行不折；車牌貼畫面上緣時翻到框下方。
   驗法：把車牌對到畫面最上方截一張，確認 `DL-7068` 這行字沒有壓在牌面上。

### 10.5 「那一幀為什麼回傳直式文字條」——build 6 起有框級日誌可查

截圖只能證明結果，證不了原因。build 5 之前手機**根本沒記框的幾何**，所以這一題無法結案；
build 6 起 `scan` 那行多帶一個 `boxes` 陣列，每個候選一筆：

| 欄位 | 意義 |
|---|---|
| `raw` | Vision 自己的文字框 `x,y,w,h`（**旋轉後**的緩衝區像素，不是螢幕像素） |
| `plate` | 經 `BoxCalibration.plateRect(from:)` 校正、高度封頂後的車牌框 |
| `aspect` | 校正後的長寬比，也就是 `PlateBoxFilter` 實際判定用的那個數字 |
| `verdict` | `plausible`／`tooSmall:<寬>`／`badAspect:<比>` — 拒因直接寫在框上 |
| `grammar` | `ok`／`reject`（`PlateReader` 的文法判定） |
| `text` | 引擎讀到的原文（截斷 24 字元） |
| `sharpness` | 有量才算；量不到就不寫（缺失不當 0） |

取回方法（手機要**解鎖**，否則 `process launch` 會 FBSOpenApplication error 7）：

```sh
xcrun devicectl device process launch --terminate-existing \
  --device 00008110-001845A81E3A201E com.kingwap99.whosecar -- -WhoseCarProbe
# 對著車牌掃約 40 秒，回 Mac：
xcrun devicectl device copy from --device 00008110-001845A81E3A201E \
  --domain-type appDataContainer --domain-identifier com.kingwap99.whosecar \
  --source "Library/Application Support/WhoseCar/probe/diagnostics/run.jsonl" \
  --destination /tmp/wc_probe/
```

看這一行就夠：`jq -c 'select(.kind=="scan") | {seq, size, lines, boxes}' /tmp/wc_probe/run.jsonl`。
判讀：若某一幀 `raw` 是 `w<h`（aspect < 1）而 `verdict` 是 `badAspect`，那就是**引擎自己回傳一條
直式文字條**、我們照實拒絕，問題在取景與語言清單而不是疊層；若 `raw` 明明是扁的、`plate` 卻變直，
才是標定/封頂的問題。**這兩種情況的修法完全不同，所以必須先拿到這行日誌才能動疊層。**

