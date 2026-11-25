# 車牌辨識（ALPR）合併索引

這個資料夾是把因為 context 太大而拆開的幾個 ALPR 對話合併起來的查閱入口。
四個對話處理的是同一套系統、同一個 GitHub repo：https://github.com/kingwap99/ALPR-123

## 1. 對話索引

| 對話 | Thread ID | 期間 | 主題與結論 |
|---|---|---|---|
| 車牌辨識 | 01a1601b-9426-79d1-adb2-d651ca247e57 | 2026-11-03 ~ 11-18 | 最初建置：在 .22 安裝 alpr-gate、接 go2rtc 與 HA、特定車牌觸發裝置。部署摘要見 2026-10-22/http-192-168-31-22-1984/outputs/alpr-deployment-summary.md。後因 context 過大中斷。 |
| 車牌辨識 telgram | 01a19d52-d287-7870-932c-bba5cc899c99 | 2026-11-03 ~ 11-18 | Telegram 通知規格；後期也用來追「.22 車牌辨識掛了」（網路掉線、IP 變更）。 |
| 新增車牌 LINE 群組通知 | 01a1e8b9-8783-70b0-8b6d-2384c25b5b62 | 2026-11-20 ~ 11-22 | LINE 群組通知（同車號 3 小時內不重複）、首次辨識即通知（first-seen）。對應 GitHub commit 11-17 / 11-21 / 11-22。 |
| 車牌辨識 亂碼（本對話） | 01a19f49-4858-70e2-bff2-1dd83b36804e | 2026-11-03 ~ 現在 | 畫面破圖／重影、解碼錯誤、.22 掉線與 IP 變更、DL7068 抓不到的原因分析。 |

## 2. 部署現況（2026-11-25）

- 主機：MacBook Air（MacBook-Air-FS.local），有線 en5 = 192.168.31.22（固定），Wi-Fi = DHCP。
- 程式：/Users/yangqingyuan/alpr-gate/（alpr_gate.py、config.yaml）
- 資料：/Users/yangqingyuan/Library/Application Support/alpr-gate/（events.db、snapshots/、clips/、roi.json、cameras.json）
- 日誌：/Users/yangqingyuan/Library/Logs/alpr-gate/stdout.log
- 服務：launchd com.local.alpr-gate（GUI LaunchAgent，重開機後需登入桌面才會啟動）、ai.go2rtc
- Web UI：http://192.168.31.22:8099/ ｜ HA 面板：http://192.168.31.252:8123/alpr-panel
- 攝影機：no15（192.168.31.227），主串 2304×1296、CBR 3072、智能編碼關閉、GOP 25。
- go2rtc：no15（原始轉發）、no15_alpr（11/22 起 6fps 轉碼給 ALPR）、no15_h264（即時牆）。

主要設定（config.yaml）：

- gate.line_y: 580、enter_direction: down、votes: 2、pending_timeout: 8
- motion.diff_threshold: 2.5、idle_poll_seconds: 8
- plates.allow: []（全部記錄）、min_ocr: 0.9
- cameras.no15.roi：已清除（2026-11-18 由使用者移除）

## 3. 版本與 GitHub 對應

- GitHub main 最新 commit：2026-11-22 15:43（台北）Add a notify-on-first-sight mode for watched plates
- .22 部署的 alpr_gate.py 以 git hash-object 比對 = ac6607e…，與 GitHub HEAD 完全相同（線上即 GitHub 版本）。
- 近期 commit：
  - 11-22 首次辨識通知（first-seen）
  - 11-21 停放車輛重拍快照、保留未送出的 LINE 訊息
  - 11-19 UNKNOWN 事件改用仍看得到車輛的畫格存快照
  - 11-18 事件快照改用「車牌讀得最好」的畫格
  - 11-17 LINE watch（3 小時去重）
  - 11-01 丟棄損壞封包、標記 snow 畫格
- 本機臨時修改（未進 GitHub）：
  - 11-05 gate 事件後抑制重複 pass 列 → 已被後續版本吸收（_mark_visit_activity 仍在程式中）。
  - 11-18 讀取/處理分離（drain）→ 當天測試無改善已還原。
  - 11-18 單次 ≥0.95 讀數也記錄（_confirmed_votes）→ 被 11-22 新版取代，目前不在程式內。

## 4. 已知問題

1. 間歇性 H.264 解碼錯誤：error while decoding MB、bad cseq，畫面出現馬賽克／殘影。集中在機器負載高（多路 go2rtc 轉碼 + VMware HA VM）時。已排除：攝影機智能編碼（已關）、線材（有線 en5、Ierrs 0）、單獨探測串流（乾淨）。尚未根治。
2. DL7068 抓不到：車位在畫面右緣，跨線瞬間只露出車頭，車牌朝牆；車牌可讀時通常已是另一條 track（記成 pass）或只讀到一次（被 2 票門檻丟棄）。11-16、11-17 有完整時間軸可對照。
3. 停止車輛事件延遲：車輛停妥後要等下一次「有動作」的處理週期才會寫入 stop（實測 30 秒～2 分鐘）。
4. 本資料夾的 repo 原本是空的：只有 .git，沒有 commit / remote；本檔為第一個 commit。

## 5. 快速檢查

    curl -s http://192.168.31.22:8099/health
    curl -s http://192.168.31.22:8099/status
    curl -s "http://192.168.31.22:8099/api/events?limit=5"
    tail -50 ~/Library/Logs/alpr-gate/stdout.log
    sqlite3 "$HOME/Library/Application Support/alpr-gate/events.db" "select id,ts,plate,direction from events order by id desc limit 10;"
    launchctl kickstart -k gui/$(id -u)/com.local.alpr-gate

## 6. 時間軸（重點）

- 2026-10-22：ALPR 部署到 .22（go2rtc、HA 整合、車庫門連動）。
- 11-01：丟棄損壞封包、snow 標記。
- 11-05：智慧編碼問題、主串位元率調整；gate 事件去重。
- 11-17：LINE watch。
- 11-18：.22 掉線（有線網卡斷、IP 變 .199）、事件快照改用最佳車牌畫格；ROI 移除。
- 11-19 ~ 11-22：UNKNOWN 快照、停放車輛重拍、首次辨識通知；no15_alpr 改 6fps。
- 11-25：確認 BJA-5650 正常辨識（事件 311、通知送達）；分析 DL7068 漏抓原因。

