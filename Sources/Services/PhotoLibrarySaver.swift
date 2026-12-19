import Foundation
import Photos

/// 在 performChanges 區塊內暫存新資產的 localIdentifier
final class LocalIDBox: @unchecked Sendable {
    var value: String?
}

/// 負責請求系統相簿權限，並透過 PHAssetCreationRequest 寫入成對 Live Photo 或靜態主畫面桌布
enum PhotoLibrarySaver {

    /// 檢查或請求相簿新增權限
    static func ensureAddPermission() async throws {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch current {
        case .authorized, .limited:
            return
        case .notDetermined:
            let granted = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard granted == .authorized || granted == .limited else {
                throw WallpaperMakerError.photoLibraryPermissionDenied
            }
        case .denied, .restricted:
            throw WallpaperMakerError.photoLibraryPermissionDenied
        @unknown default:
            throw WallpaperMakerError.photoLibraryPermissionDenied
        }
    }

    /// 將成對的靜態圖 (.jpg) 與動態影片 (.mov) 組合成原生 Live Photo 寫入 iPhone 照片相簿
    @discardableResult
    static func saveLivePhotoToLibrary(pair: LivePhotoPackager.LivePhotoPair) async throws -> String? {
        try await ensureAddPermission()

        let box = LocalIDBox()
        try await PHPhotoLibrary.shared().performChanges {
            let creationRequest = PHAssetCreationRequest.forAsset()
            box.value = creationRequest.placeholderForCreatedAsset?.localIdentifier

            let photoOptions = PHAssetResourceCreationOptions()
            photoOptions.shouldMoveFile = false
            creationRequest.addResource(
                with: .photo,
                fileURL: pair.pairedImageURL,
                options: photoOptions
            )

            let videoOptions = PHAssetResourceCreationOptions()
            videoOptions.shouldMoveFile = false
            creationRequest.addResource(
                with: .pairedVideo,
                fileURL: pair.pairedVideoURL,
                options: videoOptions
            )
        }
        return box.value
    }

    /// 將主畫面高畫質靜態圖片寫入 iPhone 照片相簿
    static func saveStaticWallpaperToLibrary(imageURL: URL) async throws {
        try await ensureAddPermission()

        try await PHPhotoLibrary.shared().performChanges {
            let creationRequest = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            creationRequest.addResource(with: .photo, fileURL: imageURL, options: options)
        }
    }
}
