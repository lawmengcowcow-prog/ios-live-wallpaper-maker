import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 建立經過旋轉校正、直向比例正規化、固定 30fps、靜音音軌保底、微運鏡光流強化與原生 mebx 穩定軌注入的合成管線
enum VideoNormalizer {

    struct NormalizedPipeline {
        let composition: AVMutableComposition
        let videoComposition: AVMutableVideoComposition
        let duration: CMTime
        let tempSilentAudioURL: URL?
        let tempMotionTemplateURL: URL?

        func cleanupTemporaryFiles() {
            if let silentURL = tempSilentAudioURL {
                try? FileManager.default.removeItem(at: silentURL)
            }
            if let tplURL = tempMotionTemplateURL {
                try? FileManager.default.removeItem(at: tplURL)
            }
        }
    }

    /// iOS 鎖定畫面 Live Photo 安全時長上下限（1.5 ~ 3.0 秒）
    static let minLiveDuration: Double = 1.5
    static let maxLiveDuration: Double = 3.0

    /// 建立裁切與直向正規化後的 Composition
    static func buildNormalizedPipeline(
        sourceURL: URL,
        startSeconds: Double,
        requestedDurationSeconds: Double,
        aspectPreset: TargetAspectPreset,
        scaleMode: ScaleFitMode,
        ensureAudioTrack: Bool,
        enableMicroMotion: Bool = false,
        injectNativeMotionTracks: Bool = false
    ) async throws -> NormalizedPipeline {
        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let assetDuration = try await asset.load(.duration)
        let totalSeconds = CMTimeGetSeconds(assetDuration)

        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw WallpaperMakerError.noVideoTrack
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let sourceVideoTrack = videoTracks.first else {
            throw WallpaperMakerError.noVideoTrack
        }

        let clampedStart = max(0, min(startSeconds, max(0, totalSeconds - 0.1)))
        let availableDuration = max(0, totalSeconds - clampedStart)
        let finalDurationSeconds = min(requestedDurationSeconds, availableDuration)

        let startTime = CMTime(seconds: clampedStart, preferredTimescale: 600)
        let clipDuration = CMTime(seconds: finalDurationSeconds, preferredTimescale: 600)
        let timeRange = CMTimeRange(start: startTime, duration: clipDuration)

        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw WallpaperMakerError.compositionSetupFailed
        }

        try compVideoTrack.insertTimeRange(timeRange, of: sourceVideoTrack, at: .zero)

        // 1. 處理音訊軌：若原片有音軌則直接裁切插入；若無音軌且需要保底，自動合成靜音 WAV 插入
        var silentWavURL: URL? = nil
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var audioInserted = false

        if let sourceAudioTrack = audioTracks.first,
           let compAudioTrack = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            do {
                try compAudioTrack.insertTimeRange(timeRange, of: sourceAudioTrack, at: .zero)
                audioInserted = true
            } catch {
                composition.removeTrack(compAudioTrack)
            }
        }

        if !audioInserted && ensureAudioTrack {
            let wavURL = try generateSilentWAVFile(durationSeconds: finalDurationSeconds)
            silentWavURL = wavURL
            let silentAsset = AVURLAsset(url: wavURL)
            if let silentTrack = (try? await silentAsset.loadTracks(withMediaType: .audio))?.first,
               let compAudioTrack = composition.addMutableTrack(
                   withMediaType: .audio,
                   preferredTrackID: kCMPersistentTrackID_Invalid
               ) {
                let silentAssetDuration = (try? await silentAsset.load(.duration)) ?? clipDuration
                let insertDuration = min(clipDuration, silentAssetDuration)
                try? compAudioTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: insertDuration),
                    of: silentTrack,
                    at: .zero
                )
            }
        }

        // 2. 注入原生 mebx 防手震運動穩定矩陣軌 (Track 0: video-orientation=1, Track 1: live-photo-info)
        let targetSize = aspectPreset.renderSize
        var motionTemplateURL: URL? = nil
        if injectNativeMotionTracks {
            if let tplURL = try? LivePhotoMotionTemplate.materializePatchedTemplateMOV(
                width: Int(targetSize.width),
                height: Int(targetSize.height)
            ) {
                motionTemplateURL = tplURL
                let tplAsset = AVURLAsset(url: tplURL)
                let tplMetaTracks = (try? await tplAsset.loadTracks(withMediaType: .metadata)) ?? []
                // 僅取前兩條 (video-orientation 與 live-photo-info)，第 3 條 still-image-time 由 Packager 精準寫入
                for tplTrack in tplMetaTracks.prefix(2) {
                    if let tplRange = try? await tplTrack.load(.timeRange),
                       tplRange.duration > .zero,
                       let compMeta = composition.addMutableTrack(
                           withMediaType: .metadata,
                           preferredTrackID: kCMPersistentTrackID_Invalid
                       ) {
                        do {
                            let srcRange = CMTimeRange(start: .zero, duration: tplRange.duration)
                            try compMeta.insertTimeRange(srcRange, of: tplTrack, at: .zero)
                            compMeta.scaleTimeRange(srcRange, toDuration: clipDuration)
                        } catch {
                            composition.removeTrack(compMeta)
                        }
                    }
                }
            }
        }

        // 3. 讀取原始尺寸與旋轉矩陣，計算無偏移的正向直式縮放平移矩陣（可選線性平滑微推鏡強化全域光流）
        let naturalSize = try await sourceVideoTrack.load(.naturalSize)
        let preferredTransform = try await sourceVideoTrack.load(.preferredTransform)

        let startTransform = computeNormalizedTransform(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            targetSize: targetSize,
            scaleMode: scaleMode,
            extraZoom: 1.000
        )

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: clipDuration)
        instruction.backgroundColor = UIColor.black.cgColor

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)
        if enableMicroMotion {
            // 1.000x -> 1.032x 平滑仿手持微推鏡，確保靜態插畫背景具備全畫面連續光流向量，防止被 PosterBoard 視為靜止圖
            let endTransform = computeNormalizedTransform(
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                targetSize: targetSize,
                scaleMode: scaleMode,
                extraZoom: 1.032
            )
            layerInstruction.setTransformRamp(
                fromStart: startTransform,
                toEnd: endTransform,
                timeRange: CMTimeRange(start: .zero, duration: clipDuration)
            )
        } else {
            layerInstruction.setTransform(startTransform, at: .zero)
        }
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = targetSize
        // 強制固定 30 fps (CFR)，消除變動幀率 (VFR) 造成的鎖定畫面動態失效
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = [instruction]

        return NormalizedPipeline(
            composition: composition,
            videoComposition: videoComposition,
            duration: clipDuration,
            tempSilentAudioURL: silentWavURL,
            tempMotionTemplateURL: motionTemplateURL
        )
    }

    /// 從正規化後的合成管線中精準擷取指定時間點的 CGImage（與輸出影片像素 100% 幾何對齊）
    static func extractNormalizedCGImage(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        at time: CMTime
    ) throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: composition)
        generator.videoComposition = videoComposition
        generator.appliesPreferredTrackTransform = false
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var actualTime: CMTime = .zero
        do {
            return try generator.copyCGImage(at: time, actualTime: &actualTime)
        } catch {
            generator.requestedTimeToleranceBefore = CMTime(value: 2, timescale: 30)
            generator.requestedTimeToleranceAfter = CMTime(value: 2, timescale: 30)
            do {
                return try generator.copyCGImage(at: time, actualTime: &actualTime)
            } catch {
                throw WallpaperMakerError.frameExtractionFailed
            }
        }
    }

    /// 供主畫面（背景畫面）使用的單幀直向高畫質靜態圖片擷取與預覽／匯出
    static func extractHomeScreenFrame(
        sourceURL: URL,
        atSeconds: Double,
        aspectPreset: TargetAspectPreset,
        scaleMode: ScaleFitMode
    ) async throws -> CGImage {
        let asset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        let totalSeconds = max(0.1, CMTimeGetSeconds(duration))

        let windowStart = max(0, min(atSeconds - 0.1, max(0, totalSeconds - 0.25)))
        let windowDuration = min(0.5, max(0.1, totalSeconds - windowStart))
        let localOffset = max(0, min(atSeconds - windowStart, windowDuration))

        let pipeline = try await buildNormalizedPipeline(
            sourceURL: sourceURL,
            startSeconds: windowStart,
            requestedDurationSeconds: windowDuration,
            aspectPreset: aspectPreset,
            scaleMode: scaleMode,
            ensureAudioTrack: false
        )
        defer { pipeline.cleanupTemporaryFiles() }

        let targetTime = CMTime(seconds: localOffset, preferredTimescale: 600)
        return try extractNormalizedCGImage(
            composition: pipeline.composition,
            videoComposition: pipeline.videoComposition,
            at: targetTime
        )
    }

    /// 將高畫質靜態 CGImage 寫入暫存 JPEG 檔案（供主畫面靜態桌布存入相簿）
    static func writeHighQualityJPEG(cgImage: CGImage) throws -> URL {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("home_wallpaper_\(UUID().uuidString).jpg")

        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.96
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        return outputURL
    }

    // MARK: - Private Helpers

    private static func computeNormalizedTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        targetSize: CGSize,
        scaleMode: ScaleFitMode,
        extraZoom: CGFloat = 1.0
    ) -> CGAffineTransform {
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedWidth = max(1, abs(transformedRect.width))
        let orientedHeight = max(1, abs(transformedRect.height))

        let normalizeOrigin = CGAffineTransform(
            translationX: -transformedRect.origin.x,
            y: -transformedRect.origin.y
        )

        let widthRatio = targetSize.width / orientedWidth
        let heightRatio = targetSize.height / orientedHeight
        let baseScale: CGFloat
        switch scaleMode {
        case .aspectFill:
            baseScale = max(widthRatio, heightRatio)
        case .aspectFit:
            baseScale = min(widthRatio, heightRatio)
        }

        let finalScale = baseScale * extraZoom
        let scaledWidth = orientedWidth * finalScale
        let scaledHeight = orientedHeight * finalScale
        let dx = (targetSize.width - scaledWidth) / 2.0
        let dy = (targetSize.height - scaledHeight) / 2.0

        return preferredTransform
            .concatenating(normalizeOrigin)
            .concatenating(CGAffineTransform(scaleX: finalScale, y: finalScale))
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
    }

    private static func generateSilentWAVFile(durationSeconds: Double) throws -> URL {
        let sampleRate: UInt32 = 44_100
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let totalSamples = max(1, UInt32(ceil(durationSeconds * Double(sampleRate))))
        let dataSize = totalSamples * bytesPerSample
        let chunkSize = 36 + dataSize
        let byteRate = sampleRate * bytesPerSample
        let blockAlign = numChannels * (bitsPerSample / 8)

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: chunkSize.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: numChannels.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { header.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { header.append(contentsOf: $0) }
        header.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataSize.littleEndian) { header.append(contentsOf: $0) }

        var wavData = header
        wavData.append(Data(count: Int(dataSize)))

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("silent_\(UUID().uuidString).wav")
        try wavData.write(to: wavURL, options: .atomic)
        return wavURL
    }
}
