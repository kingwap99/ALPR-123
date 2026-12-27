# 誰的車 / Whose Car? — iPhone 車牌掃描器

<p align="center"><img src="ios/WhoseCar/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="128" alt="誰的車 app icon"></p>

把手機對準車牌，離線讀出車號、存下時間與地點；車號在監控名單上時立刻顯示
姓名、電話與備註。全程在本機處理，沒有伺服器、不上雲。

- 規格（zh-TW）：[docs/IOS_APP_SPEC.zh-TW.md](docs/IOS_APP_SPEC.zh-TW.md)
- 建置與測試指令：[ios/README.md](ios/README.md)
- 上架進度與卡關清單：[docs/APP_STORE_SUBMISSION.zh-TW.md](docs/APP_STORE_SUBMISSION.zh-TW.md)
- 第一輪 OCR 量測（spike）：[scripts/ios_spike/README.md](scripts/ios_spike/README.md)

## 這個 repo 和 ALPR-123 的關係

本 repo 從 [kingwap99/ALPR-123](https://github.com/kingwap99/ALPR-123)（固定式相機的
自架車牌辨識服務）長出來，保留完整 git 歷史。**App 是獨立產品**：規格決策 D-5 明確
規定它不跟 ALPR-123／Home Assistant 同步。根目錄的 `alpr_gate.py`、`dashboard.html`、
`custom_components/`、`deploy/` 等是那一套服務的程式碼，和 app 共用這支分支的提交
歷史；要讀固定式相機那套請看 [ALPR-123 的 README](https://github.com/kingwap99/ALPR-123)。
本頁以下只講 app。

## 功能（規格 §3 P0，全部完成）

| 功能 | 說明 |
|---|---|
| 離線辨識 | Apple Vision OCR，四種車牌版式含機車牌（`A12-3456`）；預設 `.fast`（p50 15.8ms） |
| 即時疊層 | 車牌框＋讀取標註；監控中的車牌，框上直接顯示聯絡人第二行 |
| 多幀鎖定 | 數票一致才入庫，入庫時震動回饋；鎖定後 5 秒內可撤銷（`LockPolicy.revokeWindow`） |
| 監控名單 | 車號＋姓名／電話／備註，命中時本地通知（含靜默時段與「為什麼沒響」說明） |
| 紀錄 | 每筆留裁切圖＋完整畫面＋定位（座標離線存、地址上線補檔），可搜尋／標星／刪除 |
| 紀錄與名單連動 | 紀錄列與掃描框顯示同一行聯絡人；陌生車號點紀錄可直接加入監控 |
| 匯出 | CSV／JSON（UTF-8 BOM、CRLF）與單筆分享 |
| 診斷 | 每階段延遲 p50/p95、框級拒因日誌，設定頁可查看 |

## 倉庫結構（app 視角）

```text
ios/
  project.yml          XcodeGen spec——.xcodeproj 是產生的，不要手改
  WhoseCar/            app target：相機、UI、權限（Swift 6、iOS 18、arm64）
  WhoseCarKit/         SwiftPM package：文法、修補、閘門、名單策略、儲存、匯出
                       所有「這是車號嗎」「值得存嗎」「要響嗎」的規則都在這裡，
                       用 swift test 就能在 Mac 上重跑
  WhoseCarTests/       iOS unit tests（真 fixture 走 app 管線）
  WhoseCarUITests/     XCUITest smoke（分頁、名單、設定、小螢幕回歸）
tools/                 截圖量測、fixture 產生、ASC API 等工具腳本
docs/                  規格、上架文件（含 ALPR-123 時期的共用工務）
```

## 快速開始

```sh
# 需要 Xcode 16+（Swift 6）與 iOS 18 實機或模擬器
cd ios/WhoseCarKit && swift test          # Kit：124 tests / 26 suites
cd ios && xcodegen generate               # 異動檔案清單後要重跑
cd ios && xcodebuild -project WhoseCar.xcodeproj -scheme WhoseCar \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
```

完整指令（TestFlight 歸檔上傳、shot-ocr 截圖反查、app icon 產生等）在
[ios/README.md](ios/README.md)。

## 發行方式

目前走 TestFlight（`com.kingwap99.whosecar`）。App Store 正式上架卡在兩項授權
（規格 §12.3）：TW Plate Sans 字型的再散佈條款、ONNX 路徑的模型權重授權。
P0 的 Vision 路徑不依賴它們，TestFlight 不受影響。

## 證據文化

每個閾值都附量測來源：聚焦閘門 `0.15` 是在車牌框內量的；`.fast`／`.accurate` 的框
幾高校準（0.66/0.42 對 0.70/0.46）來自 14 個 fixture；快門走全圖 OCR 是因為預裁讓
可用率從 93% 掉到 7%。使用者實機（iPhone 13 Pro、iPhone XS）的回報一律先用他自己的
影片與截圖重現再修——標註在窄框換行、小螢幕加大字級把底部按鈕推出螢幕，都是這樣
抓出來並釘進回歸測試的。完整清單見 [ios/README.md](ios/README.md) 的
「What is measured, not assumed」。

## License

MIT。App 出貨路徑只用 Apple Vision，不附帶任何第三方模型權重；`fast-alpr` 權重的
再散佈授權仍未確定（規格 §12.3），該路徑不在 P0 app 裡。TW Plate Sans
（`assets/fonts/`）為非官方重繪字型，上架前需確認上游條款。
