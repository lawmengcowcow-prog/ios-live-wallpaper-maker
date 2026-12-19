import CoreGraphics
import Foundation
import UIKit

/// 輸出桌布的目標直向解析度規格
enum TargetAspectPreset: String, CaseIterable, Identifiable {
    case deviceNativeScreen = "device_native"
    case standardPortrait = "standard_9_16"
    case modernFullScreen = "modern_9_19_5"

    var id: String { rawValue }

    /// 讀取當前 iPhone 螢幕真實物理像素並對齊偶數（硬體視訊編碼器要求寬高為 2 的倍數）
    static var currentDeviceEvenScreenSize: CGSize {
        let bounds = UIScreen.main.nativeBounds
        let rawW = Int(min(bounds.width, bounds.height))
        let rawH = Int(max(bounds.width, bounds.height))
        let evenW = max(720, (rawW / 2) * 2)
        let evenH = max(1280, (rawH / 2) * 2)
        return CGSize(width: evenW, height: evenH)
    }

    var title: String {
        switch self {
        case .deviceNativeScreen:
            let s = Self.currentDeviceEvenScreenSize
            return "本機螢幕 1:1 像素 (\(Int(s.width))×\(Int(s.height)) 免系統縮放)"
        case .standardPortrait:
            return "標準直向 1080×1920 (9:16)"
        case .modernFullScreen:
            return "全螢幕比例 1080×2340 (9:19.5)"
        }
    }

    var renderSize: CGSize {
        switch self {
        case .deviceNativeScreen:
            return Self.currentDeviceEvenScreenSize
        case .standardPortrait:
            return CGSize(width: 1080, height: 1920)
        case .modernFullScreen:
            return CGSize(width: 1080, height: 2340)
        }
    }
}

/// V3 底層封裝策略（徹底移除外來矛盾假陀螺儀軌）
enum PackagingProfile: String, CaseIterable, Identifiable {
    case cleanHEVC = "clean_hevc"
    case cleanH264 = "clean_h264"
    case vitalityHEVC = "vitality_hevc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cleanHEVC:
            return "純淨 HEIC + HEVC (推薦：無假陀螺儀衝突)"
        case .cleanH264:
            return "純淨 HEIC + H.264 (高相容硬體解碼)"
        case .vitalityHEVC:
            return "HEIC + HEVC + 活力標籤與空間矩陣 (無假陀螺儀)"
        }
    }

    var useHEVC: Bool {
        switch self {
        case .cleanHEVC, .vitalityHEVC:
            return true
        case .cleanH264:
            return false
        }
    }

    var includeExtendedVitalityAndTransform: Bool {
        self == .vitalityHEVC
    }
}

/// 畫面縮放與裁切模式
enum ScaleFitMode: String, CaseIterable, Identifiable {
    case aspectFill = "fill"
    case aspectFit = "fit"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aspectFill:
            return "填滿無黑邊（推薦，避免黑邊靜止遭拒）"
        case .aspectFit:
            return "完整保留畫面（上下或左右補黑邊）"
        }
    }
}

/// Live Photo 鎖定畫面靜態封面幀（still-image-time）錨點位置
enum KeyFrameAnchor: String, CaseIterable, Identifiable {
    case middle = "middle"
    case start = "start"
    case end = "end"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .middle:
            return "中段定格 50%（推薦：前後皆有緩衝）"
        case .start:
            return "前段定格 20%"
        case .end:
            return "後段定格 80%"
        }
    }

    var normalizedPosition: Double {
        switch self {
        case .middle:
            return 0.50
        case .start:
            return 0.20
        case .end:
            return 0.80
        }
    }
}

/// 轉換流程統一錯誤定義
enum WallpaperMakerError: LocalizedError {
    case noVideoTrack
    case videoTooShortForLivePhoto(Double)
    case compositionSetupFailed
    case frameExtractionFailed
    case imageEncodingFailed
    case metadataCreationFailed
    case exportWriterFailed(String)
    case photoLibraryPermissionDenied
    case securityScopedAccessFailed

    var errorDescription: String? {
        switch self {
        case .noVideoTrack:
            return "找不到有效的視訊軌道，請確認影片格式是否正常。"
        case .videoTooShortForLivePhoto(let seconds):
            return String(format: "影片長度僅 %.2f 秒。iOS 鎖定畫面動態 Live Photo 強制要求至少 1.5 秒，否則會顯示「無法使用動態效果」。", seconds)
        case .compositionSetupFailed:
            return "建立視訊合成軌道失敗。"
        case .frameExtractionFailed:
            return "從已編碼 MOV 擷取同步關鍵影格失敗。"
        case .imageEncodingFailed:
            return "編碼 HEIC 靜態影像或寫入 Apple MakerNote Metadata 失敗。"
        case .metadataCreationFailed:
            return "建立 QuickTime mebx 時間軸格式描述失敗。"
        case .exportWriterFailed(let detail):
            return "封裝動態影片失敗：\(detail)"
        case .photoLibraryPermissionDenied:
            return "未取得「照片」寫入權限。請至 iOS「設定 > 隱私權與安全性 > 照片」允許本 App 存取照片。"
        case .securityScopedAccessFailed:
            return "無法讀取所選取的外部檔案權限。"
        }
    }
}
