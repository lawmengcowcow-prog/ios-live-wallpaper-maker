# Live桌布工坊 (LiveWallpaperMaker) — 免 Mac / 免付費上架 iOS 雙影片桌布轉換工具

專為 **iOS 17.0+** 設計的原生 SwiftUI 工具，讓你**在 Windows 電腦開發、透過 GitHub Actions 免費雲端編譯 `.ipa`、並使用免費 Apple ID 側載至 iPhone**，無需購買 Mac 或支付每年 $99 美元的 Apple Developer Program 費用。

---

## 功能架構與 iOS 物理限制對策

| 目標位置 | iOS 17 / 18+ 原生底層規則 | 本專案處理機制 |
| :--- | :--- | :--- |
| **鎖定畫面 (Lock Screen)** | 僅支援 **1.5 ~ 3.0 秒 Live Photo**，於喚醒螢幕瞬間播放一次並停格；對幀率、比例、音軌與時間軸 Metadata 驗證極嚴格 | 1. 滑桿裁切 `1.5 ~ 3.0s` 黃金區間並模擬預覽<br>2. 自動校正旋轉矩陣並正規化為 `1080×2340 (9:19.5)` 或 `1080×1920 (9:16)` 直向畫面<br>3. 強制重編碼為 **H.264 固定 30fps (CFR)**<br>4. **無聲影片自動合成 44.1kHz 靜音音軌**（防止無音軌影片觸發「無法使用動態效果」）<br>5. 同步寫入 `{MakerApple}` Tag `17` UUID、`com.apple.quicktime.content.identifier` 與 `com.apple.quicktime.still-image-time` 時間軸軌道，透過 `PhotoKit` 原生合體寫入相簿 |
| **主畫面 (Home Screen)** | 未越獄 iOS **完全禁止播放動態影片或 Live Photo**（強制顯示靜態圖） | 可選取**另一支獨立影片 B**，提供 `±1 幀 (1/30s)` 逐格微調擷取高畫質直向靜態桌布；另支援**一鍵均勻抽取 5 張影格**，搭配 iOS 內建「照片隨機顯示」實現多畫面自動輪播 |

---

## 步驟一：在 Windows 推送至 GitHub 免費取得 `.ipa`

1. 在 GitHub 建立一個新的存放庫（建議設為 **Public**，可享無限免費的 GitHub Actions macOS 編譯分鐘數；Private 存放庫每月亦有免費額度，但 macOS Runner 扣點倍率為 10 倍）。
2. 在本專案目錄開啟 PowerShell 終端機，執行以下指令推送原始碼：
   ```powershell
   git init
   git add .
   git commit -m "Initial commit: iOS Live Wallpaper Maker"
   git branch -M main
   git remote add origin https://github.com/<你的帳號>/<你的存放庫名稱>.git
   git push -u origin main
   ```
3. 前往 GitHub 存放庫網頁 ➔ 點擊上方 **Actions** 分頁。
4. 等待 **Build Unsigned iOS IPA** 工作流程執行完成（綠燈，約需 2 ~ 4 分鐘）。
5. 點入該次執行紀錄，滑到頁面最下方 **Artifacts** 區塊，下載 **`LiveWallpaperMaker-unsigned-ipa`** 並解壓縮，即可取得 `LiveWallpaperMaker-unsigned.ipa`。

---

## 步驟二：免付費安裝至 iPhone（二選一）

> **開啟開發者模式（首次側載必做）**：安裝第一個側載 App 後，請至 iPhone「**設定 > 隱私權與安全性 > 開發者模式**」將其開啟並重新啟動手機，再至「**設定 > 一般 > VPN 與裝置管理**」信任你的個人 Apple ID 開發者憑證。

### 方式 A：使用 Sideloadly（最簡單快速，適合單次體驗）
1. 在 Windows 安裝官方 iTunes 與 iCloud（非 Microsoft Store 版），並下載安裝 **Sideloadly**。
2. 用 USB 傳輸線將 iPhone 連接至 Windows 電腦。
3. 打開 Sideloadly，將 `LiveWallpaperMaker-unsigned.ipa` 拖曳進去，輸入你的**免費 Apple ID** 帳號，點擊 **Start** 即可完成簽章並安裝到手機桌面。
4. *注意*：免費 Apple ID 憑證有效期限為 **7 天**。Sideloadly 可勾選 Wi-Fi 自動重新整理，但需電腦開機且與手機處於同一個區域網路。

### 方式 B：使用 SideStore（推薦長期使用，免開電腦手機端自動續簽）
1. 初次在 Windows 依照 SideStore 官方指南安裝 `SideStore.ipa`、匯入配對檔（Pairing File），並於 iPhone 安裝 WireGuard / StosVPN 本機通道。
2. 將 `LiveWallpaperMaker-unsigned.ipa` 傳到 iPhone 的「檔案」App（例如透過 iCloud Drive 或 LocalSend）。
3. 在 iPhone 連線 Wi-Fi 並開啟 SideStore 本地 VPN 的狀態下，打開 **SideStore ➔ My Apps ➔ 點擊左上角 `+`**，選擇 `LiveWallpaperMaker-unsigned.ipa` 即可在手機上直接簽章安裝。
4. **設定免人工自動續簽**：打開 iOS 內建「**捷徑 (Shortcuts)**」➔「自動化」➔ 設定每天特定時間（在連接 Wi-Fi 時）自動開啟 VPN 並執行 SideStore 的「重新整理所有 App」動作，即可永久免接電腦維持有效狀態。

---

## 步驟三：在 iPhone 套用「鎖定動態 ＋ 主畫面不同背景」

1. 打開 **Live桌布工坊**：
   - 在 **「鎖定畫面 (動態)」** 分頁匯入**影片 A**，裁切 1.5 ~ 3.0 秒區間，點擊「轉為動態 Live Photo 並存入相簿」。
   - 切換至 **「主畫面 (背景)」** 分頁匯入**影片 B**，挑好影格點擊「匯出當前影格為主畫面桌布」。
2. 打開 iOS **「設定 > 背景圖片 > + 新增背景圖片」**：
   - 點選上方「**照片**」，選擇剛匯出的 **Live Photo**（預覽畫面左下角會出現原況照片圓圈圖示，**請確認該圖示未被畫上斜線**）。
   - **切勿在編輯畫面大幅雙指縮放拖拉**，直接點擊右上角「**加入**」。
   - 系統彈出選單時，點擊 **「自訂主畫面」**（不要點「設為背景圖片組」）。
   - 在主畫面自訂頁左下角點擊「**照片**」圖示，選取剛才從影片 B 匯出的**主畫面靜態桌布**（並可依喜好關閉「模糊」開關），點擊「完成」即大功告成！

---

## 專案目錄結構

```text
ios-live-wallpaper-maker/
├── .github/workflows/
│   └── build-ipa.yml               # GitHub Actions 免費 macOS 雲端無簽章打包腳本
├── Config/
│   └── Info.plist                  # App 顯示名稱與系統相簿讀寫權限宣告
├── Sources/
│   ├── LiveWallpaperMakerApp.swift # App 進入點
│   ├── Models/
│   │   ├── PickedMovie.swift       # 低記憶體串流影片載入器 (Transferable)
│   │   └── WallpaperConfig.swift   # 直向解析度、裁切模式與錯誤型別定義
│   ├── Services/
│   │   ├── VideoNormalizer.swift   # 旋轉矩陣校正、30fps CFR 與靜音 WAV 自動補齊
│   │   ├── LivePhotoPackager.swift # MakerApple Tag 17、content.identifier 與 still-image-time 封裝
│   │   └── PhotoLibrarySaver.swift # PhotoKit 原生 Live Photo 成對寫入與靜態圖儲存
│   └── Views/
│       ├── ContentView.swift       # 三分頁主框架與內建防呆排錯指南
│       ├── LockScreenVideoTab.swift# 影片 A：鎖定畫面 1.5~3.0s 裁切預覽與 Live Photo 匯出
│       └── HomeScreenFrameTab.swift# 影片 B：主畫面逐幀微調與 5 張輪播批次抽幀
└── project.yml                     # XcodeGen 專案描述檔（免 Mac 自動生成 .xcodeproj）
```
