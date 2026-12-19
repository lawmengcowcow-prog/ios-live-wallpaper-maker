import AudioToolbox
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// V4 本機原廠母片借殼移植引擎 (Native Donor Live Photo Grafter)
/// 直接以使用者手機上 100% 可開啟動態鎖屏的原廠原況照片（如 IMG_4562）作為硬體中繼資料母殼：
/// 1. 完整繼承母片 .HEIC 的全部 60+ 個 MakerApple ISP 欄位與橫向感測器 Orientation=6 幾何
/// 2. 完整無損移植母片 .MOV 的橫向 4:3 感測器尺寸 + preferredTransform、lpcm 音軌、容器 vitality-score=1 標籤與全部 3 條本機 iOS 27 mebx 軌道
enum DonorLivePhotoGrafter {

    enum FramingStyle: String, CaseIterable, Identifiable {
        case lockScreenSafeCenter = "safe_center"
        case fullSensorFill = "sensor_fill"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .lockScreenSafeCenter:
                return "鎖屏中央無損滿版（9:16 完整保留＋左右動態延伸鋪底，推薦）"
            case .fullSensorFill:
                return "直接放大填滿 3:4 母片畫布"
            }
        }
    }

    /// 執行本機母片借殼轉換，回傳可直接存入相簿的 LivePhotoPair
    static func graftVideoIntoDonorShell(
        donorLocalIdentifier: String,
        sourceVideoURL: URL,
        sourceStartSeconds: Double,
        requestedClipSeconds: Double,
        framingStyle: FramingStyle,
        enableMicroMotion: Bool
    ) async throws -> LivePhotoPackager.LivePhotoPair {
        // 1. 確認相簿完整讀取權限以提取母片原始 HEIC 與 MOV
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw WallpaperMakerError.photoLibraryPermissionDenied
        }

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [donorLocalIdentifier], options: nil)
        guard let donorAsset = fetch.firstObject else {
            throw WallpaperMakerError.exportWriterFailed("在相簿中找不到綁定的原廠原況母片，請重新選取一張原廠拍的原況照片。")
        }

        let resources = PHAssetResource.assetResources(for: donorAsset)
        guard let photoRes = resources.first(where: { $0.type == .photo }) ?? resources.first(where: { $0.type == .fullSizePhoto }),
              let videoRes = resources.first(where: { $0.type == .pairedVideo }) ?? resources.first(where: { $0.type == .fullSizePairedVideo })
        else {
            throw WallpaperMakerError.exportWriterFailed("所選母片缺少原況照片配對資源，請改選一張用 iPhone 原廠相機拍攝的原況照片。")
        }

        let tempID = UUID().uuidString
        let donorHEICURL = FileManager.default.temporaryDirectory.appendingPathComponent("donor_src_\(tempID).heic")
        let donorMOVURL = FileManager.default.temporaryDirectory.appendingPathComponent("donor_src_\(tempID).mov")
        defer {
            try? FileManager.default.removeItem(at: donorHEICURL)
            try? FileManager.default.removeItem(at: donorMOVURL)
        }

        try await dumpAssetResource(photoRes, to: donorHEICURL)
        try await dumpAssetResource(videoRes, to: donorMOVURL)

        // 2. 解析母片 .MOV 的感測器尺寸、旋轉矩陣、總時長與母片原本的 still-image-time 時間戳
        let donorVideoAsset = AVURLAsset(
            url: donorMOVURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let donorDuration = try await donorVideoAsset.load(.duration)
        let donorSeconds = CMTimeGetSeconds(donorDuration)
        guard donorSeconds.isFinite, donorSeconds >= 1.2 else {
            throw WallpaperMakerError.exportWriterFailed("母片動態影片時長異常 (\(donorSeconds)s)。")
        }

        let donorVideoTracks = try await donorVideoAsset.loadTracks(withMediaType: .video)
        guard let donorVidTrack = donorVideoTracks.first else {
            throw WallpaperMakerError.exportWriterFailed("母片缺少視訊軌。")
        }

        let donorSensorSize = try await donorVidTrack.load(.naturalSize)
        let donorPreferredTransform = try await donorVidTrack.load(.preferredTransform)
        let donorStillCMTime = await detectDonorStillImageTime(in: donorVideoAsset, fallbackDuration: donorDuration)

        // 3. 建立將使用者影片無縫映射進母片橫向感測器座標系 (如 1744x1308) 並精確對齊母片時長 (如 3.005s) 的合成管線
        let (composition, videoComposition, silentWavURL) = try await buildGraftedComposition(
            sourceURL: sourceVideoURL,
            startSeconds: sourceStartSeconds,
            requestedDurationSeconds: requestedClipSeconds,
            targetDonorDuration: donorDuration,
            donorSensorSize: donorSensorSize,
            donorPreferredTransform: donorPreferredTransform,
            framingStyle: framingStyle,
            enableMicroMotion: enableMicroMotion
        )
        defer {
            if let wav = silentWavURL {
                try? FileManager.default.removeItem(at: wav)
            }
        }

        let newAssetID = UUID().uuidString.uppercased()

        // 4. 編碼新 .MOV：掛載 donorPreferredTransform、lpcm 音軌、母片容器 mdta 標籤與母片全部 3 條原生 mebx 軌道
        let outMovieURL = try await writeGraftedMovie(
            composition: composition,
            videoComposition: videoComposition,
            donorVideoAsset: donorVideoAsset,
            donorSensorSize: donorSensorSize,
            donorPreferredTransform: donorPreferredTransform,
            newAssetIdentifier: newAssetID
        )

        // 5. 從剛編好的新 .MOV 在母片完全相同的 donorStillCMTime 處抽出「未旋轉原始感測器橫向畫面」，套用母片全部 61 欄 MakerApple 寫出 .HEIC
        do {
            let rawSensorFrame = try extractRawSensorFrame(from: outMovieURL, at: donorStillCMTime)
            let outHEICURL = try writeGraftedHEIC(
                rawSensorCGImage: rawSensorFrame,
                donorHEICURL: donorHEICURL,
                newAssetIdentifier: newAssetID
            )

            return LivePhotoPackager.LivePhotoPair(
                assetIdentifier: newAssetID,
                pairedImageURL: outHEICURL,
                pairedVideoURL: outMovieURL,
                clipDurationSeconds: donorSeconds,
                keyFrameSeconds: CMTimeGetSeconds(donorStillCMTime),
                profileLabel: "V4母片借殼[\(framingStyle.rawValue)]"
            )
        } catch {
            try? FileManager.default.removeItem(at: outMovieURL)
            throw error
        }
    }

    // MARK: - Step 1 & 2 Helpers

    private static func dumpAssetResource(_ resource: PHAssetResource, to destinationURL: URL) async throws {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: destinationURL, options: opts) { err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }
    }

    private static func detectDonorStillImageTime(in donorAsset: AVAsset, fallbackDuration: CMTime) async -> CMTime {
        if let metaTracks = try? await donorAsset.loadTracks(withMediaType: .metadata) {
            for mt in metaTracks {
                guard let reader = try? AVAssetReader(asset: donorAsset) else { continue }
                let out = AVAssetReaderTrackOutput(track: mt, outputSettings: nil)
                guard reader.canAdd(out) else { continue }
                reader.add(out)
                let adaptor = AVAssetReaderOutputMetadataAdaptor(assetReaderTrackOutput: out)
                guard reader.startReading() else { continue }
                while let group = adaptor.nextTimedMetadataGroup() {
                    for item in group.items {
                        let id = item.identifier?.rawValue ?? ""
                        if id.contains("still-image-time") {
                            reader.cancelReading()
                            return group.timeRange.start
                        }
                    }
                }
            }
        }
        return CMTime(seconds: max(0.5, CMTimeGetSeconds(fallbackDuration) * 0.5), preferredTimescale: 600)
    }

    // MARK: - Step 3: Grafted Composition in Donor Sensor Space

    private static func buildGraftedComposition(
        sourceURL: URL,
        startSeconds: Double,
        requestedDurationSeconds: Double,
        targetDonorDuration: CMTime,
        donorSensorSize: CGSize,
        donorPreferredTransform: CGAffineTransform,
        framingStyle: FramingStyle,
        enableMicroMotion: Bool
    ) async throws -> (AVMutableComposition, AVMutableVideoComposition, URL?) {
        let srcAsset = AVURLAsset(url: sourceURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let srcTotalCM = try await srcAsset.load(.duration)
        let srcTotalSec = CMTimeGetSeconds(srcTotalCM)
        guard srcTotalSec.isFinite, srcTotalSec > 0 else {
            throw WallpaperMakerError.noVideoTrack
        }

        let srcVidTracks = try await srcAsset.loadTracks(withMediaType: .video)
        guard let srcVidTrack = srcVidTracks.first else {
            throw WallpaperMakerError.noVideoTrack
        }

        let clampedStart = max(0, min(startSeconds, max(0, srcTotalSec - 0.1)))
        let availableSec = max(0.1, srcTotalSec - clampedStart)
        let sliceSec = min(requestedDurationSeconds, availableSec)
        let srcRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: sliceSec, preferredTimescale: 600)
        )

        let composition = AVMutableComposition()

        // 前景主視訊軌
        guard let fgTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw WallpaperMakerError.compositionSetupFailed
        }
        try fgTrack.insertTimeRange(srcRange, of: srcVidTrack, at: .zero)
        fgTrack.scaleTimeRange(
            CMTimeRange(start: .zero, duration: srcRange.duration),
            toDuration: targetDonorDuration
        )

        // 若為鎖屏中央無損滿版，額外建立一條放大鋪底視訊軌填滿 3:4 左右邊緣，消除靜態黑邊
        var optionalBgTrack: AVMutableCompositionTrack? = nil
        if framingStyle == .lockScreenSafeCenter,
           let bg = composition.addMutableTrack(
               withMediaType: .video,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            do {
                try bg.insertTimeRange(srcRange, of: srcVidTrack, at: .zero)
                bg.scaleTimeRange(
                    CMTimeRange(start: .zero, duration: srcRange.duration),
                    toDuration: targetDonorDuration
                )
                optionalBgTrack = bg
            } catch {
                composition.removeTrack(bg)
            }
        }

        // 音訊軌（縮放或補靜音至對齊母片 targetDonorDuration）
        var silentWavURL: URL? = nil
        let srcAudioTracks = (try? await srcAsset.loadTracks(withMediaType: .audio)) ?? []
        var audioAdded = false

        if let srcAudio = srcAudioTracks.first,
           let compAudio = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            do {
                try compAudio.insertTimeRange(srcRange, of: srcAudio, at: .zero)
                compAudio.scaleTimeRange(
                    CMTimeRange(start: .zero, duration: srcRange.duration),
                    toDuration: targetDonorDuration
                )
                audioAdded = true
            } catch {
                composition.removeTrack(compAudio)
            }
        }

        if !audioAdded {
            let donorSec = max(1.5, CMTimeGetSeconds(targetDonorDuration))
            let wavURL = try generateSilentWAV(seconds: donorSec + 0.1)
            silentWavURL = wavURL
            let wavAsset = AVURLAsset(url: wavURL)
            if let wavTrack = (try? await wavAsset.loadTracks(withMediaType: .audio))?.first,
               let compAudio = composition.addMutableTrack(
                   withMediaType: .audio,
                   preferredTrackID: kCMPersistentTrackID_Invalid
               ) {
                try? compAudio.insertTimeRange(
                    CMTimeRange(start: .zero, duration: targetDonorDuration),
                    of: wavTrack,
                    at: .zero
                )
            }
        }

        // 計算「來源畫面 -> 直立顯示畫布 (如 1308x1744) -> 母片橫向感測器畫布 (如 1744x1308)」的精確反旋合成矩陣
        let srcNaturalSize = try await srcVidTrack.load(.naturalSize)
        let srcPreferredTransform = try await srcVidTrack.load(.preferredTransform)

        let donorDisplayRect = CGRect(origin: .zero, size: donorSensorSize).applying(donorPreferredTransform)
        let displaySize = CGSize(
            width: max(2, abs(donorDisplayRect.width)),
            height: max(2, abs(donorDisplayRect.height))
        )
        let bufferToDisplay = donorPreferredTransform.concatenating(
            CGAffineTransform(translationX: -donorDisplayRect.origin.x, y: -donorDisplayRect.origin.y)
        )
        let displayToBuffer = bufferToDisplay.inverted()

        let endZoom: CGFloat = enableMicroMotion ? 1.030 : 1.000
        let fullRange = CMTimeRange(start: .zero, duration: targetDonorDuration)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = fullRange
        instruction.backgroundColor = UIColor.black.cgColor

        var layerInstructions: [AVVideoCompositionLayerInstruction] = []

        let fgFitMode: ScaleFitMode = (framingStyle == .lockScreenSafeCenter) ? .aspectFit : .aspectFill
        let fgStart = computeSourceToDisplayTransform(
            srcNaturalSize: srcNaturalSize,
            srcPreferredTransform: srcPreferredTransform,
            displaySize: displaySize,
            scaleMode: fgFitMode,
            extraZoom: 1.000
        ).concatenating(displayToBuffer)

        let fgLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: fgTrack)
        if enableMicroMotion {
            let fgEnd = computeSourceToDisplayTransform(
                srcNaturalSize: srcNaturalSize,
                srcPreferredTransform: srcPreferredTransform,
                displaySize: displaySize,
                scaleMode: fgFitMode,
                extraZoom: endZoom
            ).concatenating(displayToBuffer)
            fgLayer.setTransformRamp(fromStart: fgStart, toEnd: fgEnd, timeRange: fullRange)
        } else {
            fgLayer.setTransform(fgStart, at: .zero)
        }
        layerInstructions.append(fgLayer)

        if let bgTrack = optionalBgTrack {
            let bgStart = computeSourceToDisplayTransform(
                srcNaturalSize: srcNaturalSize,
                srcPreferredTransform: srcPreferredTransform,
                displaySize: displaySize,
                scaleMode: .aspectFill,
                extraZoom: 1.18
            ).concatenating(displayToBuffer)

            let bgLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: bgTrack)
            bgLayer.setOpacity(0.55, at: .zero)
            if enableMicroMotion {
                let bgEnd = computeSourceToDisplayTransform(
                    srcNaturalSize: srcNaturalSize,
                    srcPreferredTransform: srcPreferredTransform,
                    displaySize: displaySize,
                    scaleMode: .aspectFill,
                    extraZoom: 1.18 * endZoom
                ).concatenating(displayToBuffer)
                bgLayer.setTransformRamp(fromStart: bgStart, toEnd: bgEnd, timeRange: fullRange)
            } else {
                bgLayer.setTransform(bgStart, at: .zero)
            }
            layerInstructions.append(bgLayer)
        }

        instruction.layerInstructions = layerInstructions

        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(
            width: max(2, (Int(donorSensorSize.width) / 2) * 2),
            height: max(2, (Int(donorSensorSize.height) / 2) * 2)
        )
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
        videoComposition.instructions = [instruction]

        return (composition, videoComposition, silentWavURL)
    }

    private static func computeSourceToDisplayTransform(
        srcNaturalSize: CGSize,
        srcPreferredTransform: CGAffineTransform,
        displaySize: CGSize,
        scaleMode: ScaleFitMode,
        extraZoom: CGFloat
    ) -> CGAffineTransform {
        let rect = CGRect(origin: .zero, size: srcNaturalSize).applying(srcPreferredTransform)
        let ow = max(1, abs(rect.width))
        let oh = max(1, abs(rect.height))

        let normalize = CGAffineTransform(translationX: -rect.origin.x, y: -rect.origin.y)
        let wr = displaySize.width / ow
        let hr = displaySize.height / oh
        let baseScale = (scaleMode == .aspectFill) ? max(wr, hr) : min(wr, hr)
        let scale = baseScale * extraZoom

        let dx = (displaySize.width - ow * scale) / 2.0
        let dy = (displaySize.height - oh * scale) / 2.0

        return srcPreferredTransform
            .concatenating(normalize)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: dx, y: dy))
    }

    // MARK: - Step 4: Write Grafted .MOV (HEVC + LPCM + Donor Container Meta + Donor 3x mebx Tracks)

    private static func writeGraftedMovie(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        donorVideoAsset: AVAsset,
        donorSensorSize: CGSize,
        donorPreferredTransform: CGAffineTransform,
        newAssetIdentifier: String
    ) async throws -> URL {
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("grafted_motion_\(newAssetIdentifier).MOV")
        if FileManager.default.fileExists(atPath: outURL.path) {
            try? FileManager.default.removeItem(at: outURL)
        }

        let compReader = try AVAssetReader(asset: composition)
        let donorMetaReader = try AVAssetReader(asset: donorVideoAsset)
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mov)

        // A. 完整複製母片容器層 mdta（僅替換 content.identifier 為新 UUID 並過濾 GPS）
        writer.metadata = await cloneDonorContainerMetadata(
            from: donorVideoAsset,
            newAssetIdentifier: newAssetIdentifier
        )

        // B. 視訊軌：對齊母片橫向感測器尺寸 + 掛載母片一模一樣的 preferredTransform (Orientation 6)
        let compVidTracks = try await composition.loadTracks(withMediaType: .video)
        let readerVideoOut = AVAssetReaderVideoCompositionOutput(
            videoTracks: compVidTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        readerVideoOut.videoComposition = videoComposition
        readerVideoOut.alwaysCopiesSampleData = false
        guard compReader.canAdd(readerVideoOut) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立借殼視訊讀取器。")
        }
        compReader.add(readerVideoOut)

        let sensorW = Int(videoComposition.renderSize.width)
        let sensorH = Int(videoComposition.renderSize.height)
        let hevcSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: sensorW,
            AVVideoHeightKey: sensorH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 11_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 15
            ]
        ]
        let writerVideoIn = AVAssetWriterInput(mediaType: .video, outputSettings: hevcSettings)
        writerVideoIn.expectsMediaDataInRealTime = false
        writerVideoIn.transform = donorPreferredTransform
        guard writer.canAdd(writerVideoIn) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立借殼 HEVC 視訊寫入器。")
        }
        writer.add(writerVideoIn)

        // C. 音訊軌：採用與原廠 IMG_4562.MOV 完全一致的 Linear PCM (lpcm) 編碼！
        let compAudTracks = (try? await composition.loadTracks(withMediaType: .audio)) ?? []
        var optReaderAudioOut: AVAssetReaderAudioMixOutput? = nil
        var optWriterAudioIn: AVAssetWriterInput? = nil

        if !compAudTracks.isEmpty {
            let lpcmSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let audOut = AVAssetReaderAudioMixOutput(audioTracks: compAudTracks, audioSettings: lpcmSettings)
            audOut.alwaysCopiesSampleData = false
            let audIn = AVAssetWriterInput(mediaType: .audio, outputSettings: lpcmSettings)
            audIn.expectsMediaDataInRealTime = false

            if compReader.canAdd(audOut) && writer.canAdd(audIn) {
                compReader.add(audOut)
                writer.add(audIn)
                optReaderAudioOut = audOut
                optWriterAudioIn = audIn
            }
        }

        // D. 無損複製母片 IMG_4562.MOV 的全部 3 條本機 iOS 27 mebx 軌道（video-orientation=6, live-photo-info, still-image-time+transform）
        let donorMetaTracks = (try? await donorVideoAsset.loadTracks(withMediaType: .metadata)) ?? []
        var donorMetaPairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)] = []

        for dTrack in donorMetaTracks {
            let fds = (try? await dTrack.load(.formatDescriptions)) ?? []
            guard let hint = fds.first else { continue }
            let mOut = AVAssetReaderTrackOutput(track: dTrack, outputSettings: nil)
            mOut.alwaysCopiesSampleData = false
            let mIn = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: hint)
            mIn.expectsMediaDataInRealTime = false

            if donorMetaReader.canAdd(mOut) && writer.canAdd(mIn) {
                donorMetaReader.add(mOut)
                writer.add(mIn)
                donorMetaPairs.append((output: mOut, input: mIn))
            }
        }

        guard writer.startWriting() else {
            throw WallpaperMakerError.exportWriterFailed(writer.error?.localizedDescription ?? "Writer 啟動失敗")
        }
        guard compReader.startReading() else {
            writer.cancelWriting()
            throw WallpaperMakerError.exportWriterFailed(compReader.error?.localizedDescription ?? "CompReader 啟動失敗")
        }
        if !donorMetaPairs.isEmpty {
            guard donorMetaReader.startReading() else {
                compReader.cancelReading()
                writer.cancelWriting()
                throw WallpaperMakerError.exportWriterFailed(donorMetaReader.error?.localizedDescription ?? "DonorMetaReader 啟動失敗")
            }
        }

        writer.startSession(atSourceTime: .zero)

        try await pumpGraftedStreams(
            compReader: compReader,
            donorMetaReader: donorMetaReader,
            writer: writer,
            readerVideoOut: readerVideoOut,
            writerVideoIn: writerVideoIn,
            readerAudioOut: optReaderAudioOut,
            writerAudioIn: optWriterAudioIn,
            donorMetaPairs: donorMetaPairs
        )

        return outURL
    }

    private static func cloneDonorContainerMetadata(
        from donorAsset: AVAsset,
        newAssetIdentifier: String
    ) async -> [AVMetadataItem] {
        var result: [AVMetadataItem] = []
        var replacedID = false

        if let existing = try? await donorAsset.loadMetadata(for: .quickTimeMetadata) {
            for item in existing {
                let idStr = item.identifier?.rawValue ?? ((item.key as? String) ?? "")
                if idStr.contains("location.ISO6709") || idStr.contains("location.accuracy") {
                    continue
                }
                let loadedVal = (try? await item.load(.value)) ?? nil
                if idStr.contains("content.identifier") {
                    let idItem = AVMutableMetadataItem()
                    idItem.keySpace = .quickTimeMetadata
                    idItem.key = "com.apple.quicktime.content.identifier" as NSString
                    idItem.dataType = kCMMetadataBaseDataType_UTF8 as String
                    idItem.value = newAssetIdentifier as NSString
                    result.append(idItem)
                    replacedID = true
                } else if let mutable = item.mutableCopy() as? AVMutableMetadataItem {
                    if mutable.value == nil, let v = loadedVal {
                        mutable.value = v
                    }
                    result.append(mutable)
                }
            }
        }

        if !replacedID {
            let idItem = AVMutableMetadataItem()
            idItem.keySpace = .quickTimeMetadata
            idItem.key = "com.apple.quicktime.content.identifier" as NSString
            idItem.dataType = kCMMetadataBaseDataType_UTF8 as String
            idItem.value = newAssetIdentifier as NSString
            result.append(idItem)
        }

        return result
    }

    private static func pumpGraftedStreams(
        compReader: AVAssetReader,
        donorMetaReader: AVAssetReader,
        writer: AVAssetWriter,
        readerVideoOut: AVAssetReaderOutput,
        writerVideoIn: AVAssetWriterInput,
        readerAudioOut: AVAssetReaderOutput?,
        writerAudioIn: AVAssetWriterInput?,
        donorMetaPairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)]
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()

            let vQueue = DispatchQueue(label: "com.localtools.graft.video")
            var vDone = false
            group.enter()
            writerVideoIn.requestMediaDataWhenReady(on: vQueue) {
                if vDone { return }
                while writerVideoIn.isReadyForMoreMediaData {
                    if compReader.status == .reading, let sb = readerVideoOut.copyNextSampleBuffer() {
                        if !writerVideoIn.append(sb) {
                            vDone = true
                            writerVideoIn.markAsFinished()
                            group.leave()
                            return
                        }
                    } else {
                        vDone = true
                        writerVideoIn.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }

            if let aOut = readerAudioOut, let aIn = writerAudioIn {
                let aQueue = DispatchQueue(label: "com.localtools.graft.audio")
                var aDone = false
                group.enter()
                aIn.requestMediaDataWhenReady(on: aQueue) {
                    if aDone { return }
                    while aIn.isReadyForMoreMediaData {
                        if compReader.status == .reading, let sb = aOut.copyNextSampleBuffer() {
                            if !aIn.append(sb) {
                                aDone = true
                                aIn.markAsFinished()
                                group.leave()
                                return
                            }
                        } else {
                            aDone = true
                            aIn.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }

            for (idx, pair) in donorMetaPairs.enumerated() {
                let mQueue = DispatchQueue(label: "com.localtools.graft.meta.\(idx)")
                var mDone = false
                group.enter()
                pair.input.requestMediaDataWhenReady(on: mQueue) {
                    if mDone { return }
                    while pair.input.isReadyForMoreMediaData {
                        if donorMetaReader.status == .reading, let sb = pair.output.copyNextSampleBuffer() {
                            if !pair.input.append(sb) {
                                mDone = true
                                pair.input.markAsFinished()
                                group.leave()
                                return
                            }
                        } else {
                            mDone = true
                            pair.input.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }

            group.notify(queue: .global(qos: .userInitiated)) {
                if compReader.status == .failed {
                    writer.cancelWriting()
                    cont.resume(throwing: WallpaperMakerError.exportWriterFailed(compReader.error?.localizedDescription ?? "視訊合成讀取失敗"))
                    return
                }
                writer.finishWriting {
                    if writer.status == .completed {
                        cont.resume(returning: ())
                    } else {
                        cont.resume(throwing: WallpaperMakerError.exportWriterFailed(writer.error?.localizedDescription ?? "借殼 MOV 寫入失敗"))
                    }
                }
            }
        }
    }

    // MARK: - Step 5: Extract Raw Sensor Frame & Clone All 61 Donor MakerApple Tags into .HEIC

    private static func extractRawSensorFrame(from movieURL: URL, at time: CMTime) throws -> CGImage {
        let asset = AVURLAsset(url: movieURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let gen = AVAssetImageGenerator(asset: asset)
        // 關鍵：不套用旋轉矩陣，直接取出與母片 HEIC 相同方向 (Orientation 6 橫向 4:3) 的原始感測器幀！
        gen.appliesPreferredTrackTransform = false
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero

        var actual: CMTime = .zero
        if let img = try? gen.copyCGImage(at: time, actualTime: &actual) {
            return img
        }
        gen.requestedTimeToleranceBefore = CMTime(value: 2, timescale: 30)
        gen.requestedTimeToleranceAfter = CMTime(value: 2, timescale: 30)
        guard let fallbackImg = try? gen.copyCGImage(at: time, actualTime: &actual) else {
            throw WallpaperMakerError.frameExtractionFailed
        }
        return fallbackImg
    }

    private static func writeGraftedHEIC(
        rawSensorCGImage: CGImage,
        donorHEICURL: URL,
        newAssetIdentifier: String
    ) throws -> URL {
        guard let donorSource = CGImageSourceCreateWithURL(donorHEICURL as CFURL, nil),
              let rawProps = CGImageSourceCopyPropertiesAtIndex(donorSource, 0, nil) as? [String: Any]
        else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        // 直接對齊母片原始感測器像素尺寸（如 4032x3024），確保全部 61 個 MakerApple 內部 ROI 與座標參數 100% 吻合
        let donorW = (rawProps[kCGImagePropertyPixelWidth as String] as? Int) ?? rawSensorCGImage.width
        let donorH = (rawProps[kCGImagePropertyPixelHeight as String] as? Int) ?? rawSensorCGImage.height
        let targetW = (donorW > 0 && donorW <= 4608) ? donorW : rawSensorCGImage.width
        let targetH = (donorH > 0 && donorH <= 4608) ? donorH : rawSensorCGImage.height

        let finalCGImage = upscaleCGImageIfNeeded(rawSensorCGImage, toWidth: targetW, toHeight: targetH)

        var props = rawProps
        props.removeValue(forKey: kCGImagePropertyGPSDictionary as String)
        props[kCGImagePropertyPixelWidth as String] = finalCGImage.width
        props[kCGImagePropertyPixelHeight as String] = finalCGImage.height
        props[kCGImageDestinationLossyCompressionQuality as String] = 0.93

        // 保留母片全部 61 個 MakerApple 欄位，僅更新配對 ID (Tag "17") 與照片唯一識別碼 ("32", "43")
        var makerApple = (props[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]) ?? [:]
        makerApple["17"] = newAssetIdentifier
        if makerApple["32"] is String {
            makerApple["32"] = UUID().uuidString.uppercased()
        }
        if makerApple["43"] is String {
            makerApple["43"] = UUID().uuidString.uppercased()
        }
        props[kCGImagePropertyMakerAppleDictionary as String] = makerApple

        if var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = finalCGImage.width
            exif[kCGImagePropertyExifPixelYDimension as String] = finalCGImage.height
            props[kCGImagePropertyExifDictionary as String] = exif
        }

        let outHEICURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("grafted_still_\(newAssetIdentifier).HEIC")
        if FileManager.default.fileExists(atPath: outHEICURL.path) {
            try? FileManager.default.removeItem(at: outHEICURL)
        }

        guard let dest = CGImageDestinationCreateWithURL(
            outHEICURL as CFURL,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        CGImageDestinationAddImage(dest, finalCGImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        return outHEICURL
    }

    private static func upscaleCGImageIfNeeded(_ image: CGImage, toWidth width: Int, toHeight height: Int) -> CGImage {
        guard width != image.width || height != image.height else { return image }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? image
    }

    private static func generateSilentWAV(seconds: Double) throws -> URL {
        let sampleRate: UInt32 = 44_100
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let bytesPerSample = UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let totalSamples = max(1, UInt32(ceil(seconds * Double(sampleRate))))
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
            .appendingPathComponent("graft_silent_\(UUID().uuidString).wav")
        try wavData.write(to: wavURL, options: .atomic)
        return wavURL
    }
}
