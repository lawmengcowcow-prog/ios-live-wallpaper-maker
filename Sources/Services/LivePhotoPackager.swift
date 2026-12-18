import AudioToolbox
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 將正規化後的短影片封裝為符合 Apple 鎖定畫面嚴格驗證規格的 Live Photo 成對檔案（.jpg + .mov）
enum LivePhotoPackager {

    struct LivePhotoPair {
        let assetIdentifier: String
        let pairedImageURL: URL
        let pairedVideoURL: URL
        let clipDurationSeconds: Double
        let keyFrameSeconds: Double

        /// 寫入系統相簿完成後清理暫存檔
        func cleanupTemporaryFiles() {
            try? FileManager.default.removeItem(at: pairedImageURL)
            try? FileManager.default.removeItem(at: pairedVideoURL)
        }
    }

    private static let keyContentIdentifier = "com.apple.quicktime.content.identifier"
    private static let keyStillImageTime = "com.apple.quicktime.still-image-time"
    private static let keySpaceQuickTimeMetadata = "mdta"

    /// 執行完整 Live Photo 轉換管線
    static func createLivePhotoPair(
        sourceURL: URL,
        startSeconds: Double,
        durationSeconds: Double,
        aspectPreset: TargetAspectPreset,
        scaleMode: ScaleFitMode,
        keyFrameAnchor: KeyFrameAnchor
    ) async throws -> LivePhotoPair {
        let clampedRequestedDuration = min(
            VideoNormalizer.maxLiveDuration,
            max(VideoNormalizer.minLiveDuration, durationSeconds)
        )

        let pipeline = try await VideoNormalizer.buildNormalizedPipeline(
            sourceURL: sourceURL,
            startSeconds: startSeconds,
            requestedDurationSeconds: clampedRequestedDuration,
            aspectPreset: aspectPreset,
            scaleMode: scaleMode,
            ensureAudioTrack: true
        )
        defer {
            if let silentURL = pipeline.tempSilentAudioURL {
                try? FileManager.default.removeItem(at: silentURL)
            }
        }

        let actualSeconds = CMTimeGetSeconds(pipeline.duration)
        guard actualSeconds >= VideoNormalizer.minLiveDuration - 0.05 else {
            throw WallpaperMakerError.videoTooShortForLivePhoto(max(0, actualSeconds))
        }

        let assetIdentifier = UUID().uuidString.uppercased()

        // 計算關鍵靜態幀時間點（避開最末端 0.05s 防止硬體解碼器取幀越界）
        let rawKeySeconds = actualSeconds * keyFrameAnchor.normalizedPosition
        let safeKeySeconds = min(max(0.03, rawKeySeconds), max(0.03, actualSeconds - 0.05))
        let stillImageCMTime = CMTime(seconds: safeKeySeconds, preferredTimescale: 600)

        // 1. 擷取與影片畫面 100% 對齊的封面影格並注入 Apple MakerNote Tag "17"
        let keyCGImage = try VideoNormalizer.extractNormalizedCGImage(
            composition: pipeline.composition,
            videoComposition: pipeline.videoComposition,
            at: stillImageCMTime
        )
        let pairedImageURL = try writeLivePhotoStillImage(
            cgImage: keyCGImage,
            assetIdentifier: assetIdentifier
        )

        // 2. 編碼含 content.identifier、H.264 30fps 視訊軌、AAC 音訊軌與 still-image-time 軌道的 .mov
        do {
            let pairedVideoURL = try await writeLivePhotoMovie(
                composition: pipeline.composition,
                videoComposition: pipeline.videoComposition,
                assetIdentifier: assetIdentifier,
                stillImageTime: stillImageCMTime
            )

            return LivePhotoPair(
                assetIdentifier: assetIdentifier,
                pairedImageURL: pairedImageURL,
                pairedVideoURL: pairedVideoURL,
                clipDurationSeconds: actualSeconds,
                keyFrameSeconds: safeKeySeconds
            )
        } catch {
            try? FileManager.default.removeItem(at: pairedImageURL)
            throw error
        }
    }

    // MARK: - Still Image Packaging ({MakerApple} Tag "17")

    private static func writeLivePhotoStillImage(
        cgImage: CGImage,
        assetIdentifier: String
    ) throws -> URL {
        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_still_\(assetIdentifier).jpg")
        if FileManager.default.fileExists(atPath: imageURL.path) {
            try? FileManager.default.removeItem(at: imageURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            imageURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        // Tag "17" (0x0011) 為 Apple Live Photo ContentIdentifier 專用欄位
        let makerAppleDict: [CFString: Any] = [
            "17" as CFString: assetIdentifier
        ]
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.95,
            kCGImagePropertyMakerAppleDictionary: makerAppleDict
        ]

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        return imageURL
    }

    // MARK: - Paired QuickTime Movie Packaging (.mov)

    private static func writeLivePhotoMovie(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        assetIdentifier: String,
        stillImageTime: CMTime
    ) async throws -> URL {
        let movieURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_motion_\(assetIdentifier).mov")
        if FileManager.default.fileExists(atPath: movieURL.path) {
            try? FileManager.default.removeItem(at: movieURL)
        }

        let reader = try AVAssetReader(asset: composition)
        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)

        // A. 寫入容器層 Content Identifier Metadata
        let contentIdItem = AVMutableMetadataItem()
        contentIdItem.keySpace = .quickTimeMetadata
        contentIdItem.key = keyContentIdentifier as NSString
        contentIdItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        contentIdItem.value = assetIdentifier as NSString
        writer.metadata = [contentIdItem]

        // B. 設定視訊讀寫管線 (H.264, 固定 30fps, 12 Mbps 高畫質)
        let videoTracks = try await composition.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else {
            throw WallpaperMakerError.noVideoTrack
        }

        let readerVideoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )
        readerVideoOutput.videoComposition = videoComposition
        readerVideoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerVideoOutput) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立視訊讀取管線。")
        }
        reader.add(readerVideoOutput)

        let targetWidth = Int(videoComposition.renderSize.width)
        let targetHeight = Int(videoComposition.renderSize.height)
        let videoOutputSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: targetWidth,
            AVVideoHeightKey: targetHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 12_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let writerVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoOutputSettings)
        writerVideoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerVideoInput) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立 H.264 視訊寫入管線。")
        }
        writer.add(writerVideoInput)

        // C. 設定音訊讀寫管線 (AAC Stereo 44.1kHz，確保鎖定畫面引擎驗證通過)
        let audioTracks = (try? await composition.loadTracks(withMediaType: .audio)) ?? []
        var optionalReaderAudioOutput: AVAssetReaderAudioMixOutput? = nil
        var optionalWriterAudioInput: AVAssetWriterInput? = nil

        if !audioTracks.isEmpty {
            let readerAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let audioOutput = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: readerAudioSettings
            )
            audioOutput.alwaysCopiesSampleData = false

            let writerAudioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 64_000
            ]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: writerAudioSettings)
            audioInput.expectsMediaDataInRealTime = false

            if reader.canAdd(audioOutput) && writer.canAdd(audioInput) {
                reader.add(audioOutput)
                writer.add(audioInput)
                optionalReaderAudioOutput = audioOutput
                optionalWriterAudioInput = audioInput
            }
        }

        // D. 設定 Timed Metadata 軌道 (com.apple.quicktime.still-image-time)
        let (metadataAdaptor, metadataInput) = try makeStillImageTimeMetadataAdaptor()
        guard writer.canAdd(metadataInput) else {
            throw WallpaperMakerError.exportWriterFailed("無法加入 still-image-time 時間軸軌道。")
        }
        writer.add(metadataInput)

        // E. 啟動非同步讀寫迴圈
        guard writer.startWriting() else {
            let msg = writer.error?.localizedDescription ?? "AVAssetWriter 啟動失敗"
            throw WallpaperMakerError.exportWriterFailed(msg)
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            let msg = reader.error?.localizedDescription ?? "AVAssetReader 啟動失敗"
            throw WallpaperMakerError.exportWriterFailed(msg)
        }

        writer.startSession(atSourceTime: .zero)

        // 寫入單一關鍵時間點標記並關閉 Metadata 軌
        let stillMarkerItem = AVMutableMetadataItem()
        stillMarkerItem.keySpace = .quickTimeMetadata
        stillMarkerItem.key = keyStillImageTime as NSString
        stillMarkerItem.dataType = kCMMetadataBaseDataType_SInt8 as String
        stillMarkerItem.value = NSNumber(value: Int8(-1)) // 0xFF

        let singleFrameDuration = CMTime(value: 1, timescale: 30)
        let timedGroup = AVTimedMetadataGroup(
            items: [stillMarkerItem],
            timeRange: CMTimeRange(start: stillImageTime, duration: singleFrameDuration)
        )
        metadataAdaptor.append(timedGroup)
        metadataInput.markAsFinished()

        try await pumpTracksUntilFinished(
            reader: reader,
            writer: writer,
            readerVideoOutput: readerVideoOutput,
            writerVideoInput: writerVideoInput,
            readerAudioOutput: optionalReaderAudioOutput,
            writerAudioInput: optionalWriterAudioInput
        )

        return movieURL
    }

    private static func makeStillImageTimeMetadataAdaptor() throws -> (
        adaptor: AVAssetWriterInputMetadataAdaptor,
        input: AVAssetWriterInput
    ) {
        let identifier = "\(keySpaceQuickTimeMetadata)/\(keyStillImageTime)"
        let spec: NSDictionary = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: identifier as NSString,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: kCMMetadataBaseDataType_SInt8
        ]

        var formatDesc: CMMetadataFormatDescription? = nil
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray,
            formatDescriptionOut: &formatDesc
        )

        guard status == noErr, let validFormatDesc = formatDesc else {
            throw WallpaperMakerError.metadataCreationFailed
        }

        let input = AVAssetWriterInput(
            mediaType: .metadata,
            outputSettings: nil,
            sourceFormatHint: validFormatDesc
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: input)
        return (adaptor, input)
    }

    private static func pumpTracksUntilFinished(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        readerVideoOutput: AVAssetReaderOutput,
        writerVideoInput: AVAssetWriterInput,
        readerAudioOutput: AVAssetReaderOutput?,
        writerAudioInput: AVAssetWriterInput?
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let dispatchGroup = DispatchGroup()

            let videoQueue = DispatchQueue(label: "com.localtools.livewallpaper.videoPump")
            var videoDone = false
            dispatchGroup.enter()
            writerVideoInput.requestMediaDataWhenReady(on: videoQueue) {
                if videoDone { return }
                while writerVideoInput.isReadyForMoreMediaData {
                    if reader.status == .reading, let sampleBuffer = readerVideoOutput.copyNextSampleBuffer() {
                        if !writerVideoInput.append(sampleBuffer) {
                            videoDone = true
                            writerVideoInput.markAsFinished()
                            dispatchGroup.leave()
                            return
                        }
                    } else {
                        videoDone = true
                        writerVideoInput.markAsFinished()
                        dispatchGroup.leave()
                        return
                    }
                }
            }

            if let audioOutput = readerAudioOutput, let audioInput = writerAudioInput {
                let audioQueue = DispatchQueue(label: "com.localtools.livewallpaper.audioPump")
                var audioDone = false
                dispatchGroup.enter()
                audioInput.requestMediaDataWhenReady(on: audioQueue) {
                    if audioDone { return }
                    while audioInput.isReadyForMoreMediaData {
                        if reader.status == .reading, let sampleBuffer = audioOutput.copyNextSampleBuffer() {
                            if !audioInput.append(sampleBuffer) {
                                audioDone = true
                                audioInput.markAsFinished()
                                dispatchGroup.leave()
                                return
                            }
                        } else {
                            audioDone = true
                            audioInput.markAsFinished()
                            dispatchGroup.leave()
                            return
                        }
                    }
                }
            }

            dispatchGroup.notify(queue: .global(qos: .userInitiated)) {
                if reader.status == .failed {
                    writer.cancelWriting()
                    let errMsg = reader.error?.localizedDescription ?? "讀取視訊樣本失敗"
                    continuation.resume(throwing: WallpaperMakerError.exportWriterFailed(errMsg))
                    return
                }

                writer.finishWriting {
                    if writer.status == .completed {
                        continuation.resume(returning: ())
                    } else {
                        let errMsg = writer.error?.localizedDescription ?? "寫入 .mov 容器失敗"
                        continuation.resume(throwing: WallpaperMakerError.exportWriterFailed(errMsg))
                    }
                }
            }
        }
    }
}
