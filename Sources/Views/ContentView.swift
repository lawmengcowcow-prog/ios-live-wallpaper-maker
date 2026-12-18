import SwiftUI

struct ContentView: View {
    @State private var sharedLockScreenVideoURL: URL? = nil

    var body: some View {
        TabView {
            NavigationStack {
                LockScreenVideoTab(exportedSourceVideoURL: $sharedLockScreenVideoURL)
            }
            .tabItem {
                Label("鎖定畫面 (動態)", systemImage: "lock.iphone")
            }

            NavigationStack {
                HomeScreenFrameTab(lockScreenVideoURL: sharedLockScreenVideoURL)
            }
            .tabItem {
                Label("主畫面 (背景)", systemImage: "apps.iphone")
            }

            NavigationStack {
                SetupGuideView()
            }
            .tabItem {
                Label("套用與排錯", systemImage: "checklist")
            }
        }
    }
}

/// 內建套用步驟與 iOS「無法使用動態效果」防呆檢查清單
struct SetupGuideView: View {
    var body: some View {
        List {
            Section("步驟一：套用雙桌布（鎖定動態 ＋ 主畫面不同背景）") {
                Label("確認兩支影片已分別在本 App 匯出至系統「照片」相簿。", systemImage: "1.circle.fill")
                Label("前往 iOS「設定 > 背景圖片 > 新增背景圖片」，點擊「照片」並選取剛匯出的【Live Photo】（左上角有原況照片圖示）。", systemImage: "2.circle.fill")
                Label("確認畫面左下角的「原況照片動態播放按鈕」為開啟狀態（無斜線），點擊右上角「加入」。", systemImage: "3.circle.fill")
                Label("跳出彈窗時，點擊【自訂主畫面】（不要點設為背景圖片組），再點左下角「照片」圖示，選取第二分頁匯出的【主畫面靜態桌布】並按完成。", systemImage: "4.circle.fill")
            }

            Section("步驟二：若鎖定畫面不會動／顯示「無法使用動態效果」") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. 關閉「低耗電模式」")
                        .font(.headline)
                    Text("電池圖示為黃色時，iOS 會全域強制停用所有鎖定畫面 Live Photo 動態播放。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("2. 關閉「減少動態效果」")
                        .font(.headline)
                    Text("請檢查「設定 > 輔助使用 > 動態效果」，確保「減少動態效果」為關閉狀態。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("3. 套用時勿大幅雙指放大或拖曳")
                        .font(.headline)
                    Text("本 App 已將影片正規化為手機直向比例，在系統桌布編輯器中大幅縮放可能觸發 iOS 邊界裁切保護而關閉動態。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("4. 正確觸發方式：喚醒螢幕自動播放一次")
                        .font(.headline)
                    Text("iOS 17+ 鎖定畫面是在「按電源鍵關閉螢幕後重新點亮喚醒」的瞬間自動播放一次（1.5~3 秒），並非長按螢幕觸發。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("套用與防呆指南")
    }
}
