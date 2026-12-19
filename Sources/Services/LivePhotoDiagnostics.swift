@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import Photos
import PhotosUI

/// 匯出後讀回檔案，產出可截圖回報的診斷文字，用來找出 iOS 桌布引擎拒絕動態效果的原因
enum LivePhotoDiagnostics {

    // MARK: - 匯出前（暫存檔）報告

    static func fileReport(pair: LivePhotoPackager.LivePhotoPair) async -> String {
        var lines: [String] = []
        lines.append("=== 匯出檔案診斷 ===")
        lines.append("預期配對 ID: \(pair.assetIdentifier)")
        lines.append(String(format: "定格時間: %.3f 秒 / 片長 %.3f 秒", pair.keyFrameSeconds, pair.clipDurationSeconds))
        lines.append(contentsOf: imageSection(url: pair.pairedImageURL, expectedID: pair.assetIdentifier, title: "靜態圖(暫存)"))
        lines.append(contentsOf: await videoSection(url: pair.pairedVideoURL, expectedID: pair.assetIdentifier, title: "動態影片(暫存)"))
        lines.append("【PHLivePhoto 驗證】" + (await validateLivePhoto(imageURL: pair.pairedImageURL, videoURL: pair.pairedVideoURL)))
        return lines.joined(separator: "\n")
    }

    // MARK: - 相簿內實際儲存版本報告

    static func libraryReport(localIdentifier: String) async -> String {
        var lines: [String] = ["=== 相簿內實際儲存的檔案 ==="]
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            return "未取得相簿讀取權限，無法檢查（請到 設定 > 隱私權 > 照片 改為『所有照片』後重試）。"
        }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetch.firstObject else {
            return "在相簿中找不到剛存入的項目。"
        }
        lines.append("是否為原況照片(photoLive): \(asset.mediaSubtypes.contains(.photoLive))")
        lines.append("像素: \(asset.pixelWidth)x\(asset.pixelHeight)")

        let resources = PHAssetResource.assetResources(for: asset)
        for r in resources {
            lines.append("資源 type=\(resourceName(r.type)) 檔名=\(r.originalFilename) uti=\(r.uniformTypeIdentifier)")
        }

        for r in resources where r.type == .photo || r.type == .pairedVideo {
            let ext = (r.originalFilename as NSString).pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("lib_\(UUID().uuidString).\(ext.isEmpty ? "bin" : ext)")
            defer { try? FileManager.default.removeItem(at: dest) }
            do {
                try await writeResource(r, to: dest)
                if r.type == .photo {
                    lines.append(contentsOf: imageSection(url: dest, expectedID: nil, title: "靜態圖(相簿內)"))
                } else {
                    lines.append(contentsOf: await videoSection(url: dest, expectedID: nil, title: "動態影片(相簿內)"))
                }
            } catch {
                lines.append("讀出資源失敗: \(error.localizedDescription)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 靜態圖

    private static func imageSection(url: URL, expectedID: String?, title: String) -> [String] {
        var out = ["【\(title)】"]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return out + ["無法開啟影像"]
        }
        out.append("格式: \(CGImageSourceGetType(src) as String? ?? "?")")
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return out + ["無法讀取屬性"]
        }
        let w = props[kCGImagePropertyPixelWidth] ?? "?"
        let h = props[kCGImagePropertyPixelHeight] ?? "?"
        out.append("像素: \(w)x\(h)")
        if let maker = props[kCGImagePropertyMakerAppleDictionary] as? [AnyHashable: Any] {
            out.append("MakerApple 欄位: \(maker.keys.map { "\($0)" }.sorted().joined(separator: ","))")
            let id = (maker["17"] as? String) ?? (maker[17] as? String)
            out.append("MakerApple[17] 配對ID: \(id ?? "【缺少】")")
            if let expectedID {
                out.append("與預期 ID 相符: \(id == expectedID)")
            }
        } else {
            out.append("MakerApple: 【完全沒有】")
        }
        return out
    }

    // MARK: - 影片

    private static func videoSection(url: URL, expectedID: String?, title: String) async -> [String] {
        var out = ["【\(title)】"]
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            out.append(String(format: "長度: %.3f 秒", CMTimeGetSeconds(duration)))

            let tracks = try await asset.load(.tracks)
            for t in tracks {
                var line = "軌道 type=\(t.mediaType.rawValue)"
                if let fds = try? await t.load(.formatDescriptions) {
                    let codes = fds.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) }
                    line += " codec=\(codes.joined(separator: ","))"
                }
                if t.mediaType == .video {
                    let size = try await t.load(.naturalSize)
                    let fps = try await t.load(.nominalFrameRate)
                    let rate = try await t.load(.estimatedDataRate)
                    line += " \(Int(size.width))x\(Int(size.height)) fps=\(String(format: "%.2f", fps)) bitrate=\(Int(rate / 1000))kbps"
                }
                out.append(line)
            }

            var foundContentID: String? = nil
            let formats = try await asset.load(.availableMetadataFormats)
            out.append("中繼格式: \(formats.map { $0.rawValue }.joined(separator: ","))")
            for f in formats {
                let items = try await asset.loadMetadata(for: f)
                for item in items {
                    let id = item.identifier?.rawValue ?? ((item.key as? String) ?? "?")
                    let val: String
                    if let v = try? await item.load(.value) { val = String(describing: v) } else { val = "nil" }
                    out.append("容器中繼 \(id) = \(val)")
                    if id.contains("content.identifier") { foundContentID = val }
                }
            }
            if let foundContentID {
                if let expectedID { out.append("content.identifier 與預期相符: \(foundContentID == expectedID)") }
            } else {
                out.append("content.identifier: 【缺少】")
            }

            let metaTracks = try await asset.loadTracks(withMediaType: .metadata)
            out.append("時間軸中繼軌數量: \(metaTracks.count)")
            var foundStill = false
            for mt in metaTracks {
                guard let reader = try? AVAssetReader(asset: asset) else { continue }
                let output = AVAssetReaderTrackOutput(track: mt, outputSettings: nil)
                guard reader.canAdd(output) else { continue }
                reader.add(output)
                let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: output)
                guard reader.startReading() else { continue }
                while let group = adaptor.nextTimedMetadataGroup() {
                    for item in group.items {
                        let id = item.identifier?.rawValue ?? "?"
                        let val = item.value.map { String(describing: $0) } ?? "nil"
                        out.append(String(format: "時間軸中繼 %@ = %@ @%.3fs (dur %.3fs)", id, val,
                                          CMTimeGetSeconds(group.timeRange.start),
                                          CMTimeGetSeconds(group.timeRange.duration)))
                        if id.contains("still-image-time") { foundStill = true }
                    }
                }
            }
            if !foundStill { out.append("still-image-time: 【缺少】") }
        } catch {
            out.append("讀取失敗: \(error.localizedDescription)")
        }
        return out
    }

    // MARK: - PHLivePhoto 驗證

    private static func validateLivePhoto(imageURL: URL, videoURL: URL) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            var finished = false
            PHLivePhoto.request(
                withResourceFileURLs: [imageURL, videoURL],
                placeholderImage: nil,
                targetSize: .zero,
                contentMode: .aspectFit
            ) { livePhoto, info in
                if (info[PHLivePhotoInfoIsDegradedKey] as? Bool) == true { return }
                if finished { return }
                finished = true
                if livePhoto != nil {
                    continuation.resume(returning: "系統可組成 PHLivePhoto（配對有效）")
                } else {
                    let err = (info[PHLivePhotoInfoErrorKey] as? NSError)?.localizedDescription ?? "未知"
                    continuation.resume(returning: "【失敗】\(err)")
                }
            }
        }
    }

    // MARK: - Helpers

    private static func writeResource(_ r: PHAssetResource, to url: URL) async throws {
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: r, toFile: url, options: opts) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
    }

    private static func resourceName(_ t: PHAssetResourceType) -> String {
        switch t {
        case .photo: return "photo"
        case .video: return "video"
        case .audio: return "audio"
        case .alternatePhoto: return "alternatePhoto"
        case .fullSizePhoto: return "fullSizePhoto"
        case .fullSizeVideo: return "fullSizeVideo"
        case .adjustmentData: return "adjustmentData"
        case .adjustmentBasePhoto: return "adjustmentBasePhoto"
        case .pairedVideo: return "pairedVideo"
        case .fullSizePairedVideo: return "fullSizePairedVideo"
        case .adjustmentBasePairedVideo: return "adjustmentBasePairedVideo"
        @unknown default: return "raw\(t.rawValue)"
        }
    }

    private static func fourCC(_ v: FourCharCode) -> String {
        let bytes = [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        return String(bytes: bytes, encoding: .ascii) ?? "\(v)"
    }
}
