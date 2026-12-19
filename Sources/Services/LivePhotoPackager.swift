import AudioToolbox
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// V3 Live Photo 封裝器：
/// 1. 移除會與實際畫面光流衝突的外來假陀螺儀軌 (live-photo-info)
/// 2. 改為「先編碼完成 .mov ➔ 再直接從該 .mov 抽出 stillImageTime 當幀像素編碼為 .heic」，確保色彩與幀時間 100% 零誤差同步
enum LivePhotoPackager {

    struct LivePhotoPair {
        let assetIdentifier: String
        let pairedImageURL: URL
        let pairedVideoURL: URL
        let clipDurationSeconds: Double
        let keyFrameSeconds: Double
        let profileLabel: String

        func cleanupTemporaryFiles() {
            try? FileManager.default.removeItem(at: pairedImageURL)
            try? FileManager.default.removeItem(at: pairedVideoURL)
        }
    }

    private static let keyContentIdentifier = "com.apple.quicktime.content.identifier"
    private static let keyStillImageTime = "com.apple.quicktime.still-image-time"
    private static let keyStillImageTransform = "com.apple.quicktime.live-photo-still-image-transform"
    private static let keyStillImageRefDims = "com.apple.quicktime.live-photo-still-image-transform-reference-dimensions"
    private static let keyLivePhotoAuto = "com.apple.quicktime.live-photo.auto"
    private static let keyFullFrameRateIntent = "com.apple.quicktime.full-frame-rate-playback-intent"
    private static let keyVitalityScore = "com.apple.quicktime.live-photo.vitality-score"
    private static let keyVitalityVersion = "com.apple.quicktime.live-photo.vitality-scoring-version"
    private static let keyMake = "com.apple.quicktime.make"
    private static let keyModel = "com.apple.quicktime.model"
    private static let keySoftware = "com.apple.quicktime.software"
    private static let keyCreationDate = "com.apple.quicktime.creationdate"
    private static let keySpaceQuickTimeMetadata = "mdta"

    /// 執行 V3 零誤差同步 Live Photo 轉換管線
    static func createLivePhotoPair(
        sourceURL: URL,
        startSeconds: Double,
        durationSeconds: Double,
        aspectPreset: TargetAspectPreset,
        scaleMode: ScaleFitMode,
        keyFrameAnchor: KeyFrameAnchor,
        enableMicroMotion: Bool = false,
        profile: PackagingProfile = .cleanHEVC
    ) async throws -> LivePhotoPair {
        let clampedRequestedDuration = min(
            VideoNormalizer.maxLiveDuration,
            max(VideoNormalizer.minLiveDuration, durationSeconds)
        )

        // V3 預設不注入外來假陀螺儀軌 (injectNativeMotionTracks: false)，避免陀螺儀向量與畫面光流矛盾遭拒
        let pipeline = try await VideoNormalizer.buildNormalizedPipeline(
            sourceURL: sourceURL,
            startSeconds: startSeconds,
            requestedDurationSeconds: clampedRequestedDuration,
            aspectPreset: aspectPreset,
            scaleMode: scaleMode,
            ensureAudioTrack: true,
            enableMicroMotion: enableMicroMotion,
            injectNativeMotionTracks: false
        )
        defer { pipeline.cleanupTemporaryFiles() }

        let actualSeconds = CMTimeGetSeconds(pipeline.duration)
        guard actualSeconds >= VideoNormalizer.minLiveDuration - 0.05 else {
            throw WallpaperMakerError.videoTooShortForLivePhoto(max(0, actualSeconds))
        }

        let assetIdentifier = UUID().uuidString.uppercased()

        // 精準對齊 30fps 整數幀索引 (timescale = 30)，消除任何浮點數 timescale 捨入誤差
        let totalFrames = max(30, Int(floor(actualSeconds * 30.0)))
        let minMarginFrames = min(6, max(2, totalFrames / 6))
        let rawTargetFrame = Int(round(Double(totalFrames) * keyFrameAnchor.normalizedPosition))
        let clampedFrameIndex = min(
            max(minMarginFrames, rawTargetFrame),
            max(minMarginFrames, totalFrames - minMarginFrames)
        )
        let stillImageCMTime = CMTime(value: Int64(clampedFrameIndex), timescale: 30)
        let alignedKeySeconds = CMTimeGetSeconds(stillImageCMTime)

        // 步驟 1：先編碼產出最終 .mov 檔案
        let pairedVideoURL = try await writeLivePhotoMovie(
            composition: pipeline.composition,
            videoComposition: pipeline.videoComposition,
            assetIdentifier: assetIdentifier,
            stillImageTime: stillImageCMTime,
            profile: profile
        )

        // 步驟 2：直接從剛編碼完成的 .mov 中解碼出 stillImageCMTime 那一幀，存成 .heic，確保色彩與幾何 100% 零差異！
        do {
            let exactCGImage = try extractExactFrameFromEncodedMovie(
                movieURL: pairedVideoURL,
                at: stillImageCMTime
            )
            let pairedImageURL = try writeLivePhotoStillHEIC(
                cgImage: exactCGImage,
                assetIdentifier: assetIdentifier,
                includeCameraEXIF: profile.includeExtendedVitalityAndTransform
            )

            return LivePhotoPair(
                assetIdentifier: assetIdentifier,
                pairedImageURL: pairedImageURL,
                pairedVideoURL: pairedVideoURL,
                clipDurationSeconds: actualSeconds,
                keyFrameSeconds: alignedKeySeconds,
                profileLabel: "\(profile.rawValue) (\(Int(aspectPreset.renderSize.width))x\(Int(aspectPreset.renderSize.height)))"
            )
        } catch {
            try? FileManager.default.removeItem(at: pairedVideoURL)
            throw error
        }
    }

    // MARK: - Exact Frame Extraction from Encoded .mov

    private static func extractExactFrameFromEncodedMovie(
        movieURL: URL,
        at targetTime: CMTime
    ) throws -> CGImage {
        let encodedAsset = AVURLAsset(
            url: movieURL,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
        let generator = AVAssetImageGenerator(asset: encodedAsset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var actualTime: CMTime = .zero
        do {
            return try generator.copyCGImage(at: targetTime, actualTime: &actualTime)
        } catch {
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 30)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
            do {
                return try generator.copyCGImage(at: targetTime, actualTime: &actualTime)
            } catch {
                throw WallpaperMakerError.frameExtractionFailed
            }
        }
    }

    // MARK: - HEIC Still Image Packaging ({MakerApple} Tag "17")

    private static func writeLivePhotoStillHEIC(
        cgImage: CGImage,
        assetIdentifier: String,
        includeCameraEXIF: Bool
    ) throws -> URL {
        let heicURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_still_\(assetIdentifier).heic")
        if FileManager.default.fileExists(atPath: heicURL.path) {
            try? FileManager.default.removeItem(at: heicURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            heicURL as CFURL,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        let makerAppleDict: [CFString: Any] = [
            "17" as CFString: assetIdentifier
        ]

        var properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.93,
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyMakerAppleDictionary: makerAppleDict
        ]

        if includeCameraEXIF {
            let exifFormatter = DateFormatter()
            exifFormatter.locale = Locale(identifier: "en_US_POSIX")
            exifFormatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            let nowExif = exifFormatter.string(from: Date())

            properties[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone",
                kCGImagePropertyTIFFDateTime: nowExif,
                kCGImagePropertyTIFFOrientation: 1
            ] as [CFString: Any]

            properties[kCGImagePropertyExifDictionary] = [
                kCGImagePropertyExifDateTimeOriginal: nowExif,
                kCGImagePropertyExifDateTimeDigitized: nowExif,
                kCGImagePropertyExifPixelXDimension: cgImage.width,
                kCGImagePropertyExifPixelYDimension: cgImage.height
            ] as [CFString: Any]
        }

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        return heicURL
    }

    // MARK: - Paired QuickTime Movie Packaging (.mov)

    private static func writeLivePhotoMovie(
        composition: AVComposition,
        videoComposition: AVVideoComposition,
        assetIdentifier: String,
        stillImageTime: CMTime,
        profile: PackagingProfile
    ) async throws -> URL {
        let movieURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_motion_\(assetIdentifier).mov")
        if FileManager.default.fileExists(atPath: movieURL.path) {
            try? FileManager.default.removeItem(at: movieURL)
        }

        let reader = try AVAssetReader(asset: composition)
        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)

        // A. 容器層 Metadata
        writer.metadata = buildContainerMetadataItems(
            assetIdentifier: assetIdentifier,
            extended: profile.includeExtendedVitalityAndTransform
        )

        // B. 視訊軌（緊密 KeyFrame Interval = 15，確保 PosterBoard 快速定位與補幀）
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

        var writerVideoInput: AVAssetWriterInput
        if profile.useHEVC {
            let hevcSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: targetWidth,
                AVVideoHeightKey: targetHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 10_000_000,
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoMaxKeyFrameIntervalKey: 15
                ]
            ]
            let candidate = AVAssetWriterInput(mediaType: .video, outputSettings: hevcSettings)
            candidate.expectsMediaDataInRealTime = false
            if writer.canAdd(candidate) {
                writerVideoInput = candidate
            } else {
                writerVideoInput = makeH264WriterInput(width: targetWidth, height: targetHeight)
            }
        } else {
            writerVideoInput = makeH264WriterInput(width: targetWidth, height: targetHeight)
        }

        guard writer.canAdd(writerVideoInput) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立視訊寫入管線。")
        }
        writer.add(writerVideoInput)

        // C. 音訊軌 (AAC Stereo 44.1kHz)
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

        // D. Timed Metadata 軌（純淨模式僅寫單純標準 still-image-time；進階模式附加 3x3 單位對齊矩陣）
        var fullTransformFormatDesc: CMMetadataFormatDescription? = nil
        var stillTrackInput: AVAssetWriterInput
        var simpleAdaptor: AVAssetWriterInputMetadataAdaptor? = nil

        if profile.includeExtendedVitalityAndTransform,
           let validFullDesc = try? makeFullStillImageMetadataFormatDescription() {
            let input = AVAssetWriterInput(
                mediaType: .metadata,
                outputSettings: nil,
                sourceFormatHint: validFullDesc
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                fullTransformFormatDesc = validFullDesc
                stillTrackInput = input
                writer.add(stillTrackInput)
            } else {
                let (adaptor, fallbackInput) = try makeSimpleStillImageTimeAdaptor()
                stillTrackInput = fallbackInput
                simpleAdaptor = adaptor
                writer.add(stillTrackInput)
            }
        } else {
            let (adaptor, fallbackInput) = try makeSimpleStillImageTimeAdaptor()
            stillTrackInput = fallbackInput
            simpleAdaptor = adaptor
            guard writer.canAdd(stillTrackInput) else {
                throw WallpaperMakerError.exportWriterFailed("無法加入 still-image-time 軌道。")
            }
            writer.add(stillTrackInput)
        }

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

        let singleFrameDuration = CMTime(value: 1, timescale: 30)
        if let validFullDesc = fullTransformFormatDesc,
           let rawSample = makeFullStillImageBoxedSampleBuffer(
               formatDescription: validFullDesc,
               presentationTime: stillImageTime,
               duration: singleFrameDuration,
               width: Float(targetWidth),
               height: Float(targetHeight)
           ) {
            _ = stillTrackInput.append(rawSample)
        } else if let adaptor = simpleAdaptor {
            let stillMarkerItem = AVMutableMetadataItem()
            stillMarkerItem.keySpace = .quickTimeMetadata
            stillMarkerItem.key = keyStillImageTime as NSString
            stillMarkerItem.dataType = kCMMetadataBaseDataType_SInt8 as String
            stillMarkerItem.value = NSNumber(value: Int8(0))
            let timedGroup = AVTimedMetadataGroup(
                items: [stillMarkerItem],
                timeRange: CMTimeRange(start: stillImageTime, duration: singleFrameDuration)
            )
            adaptor.append(timedGroup)
        }
        stillTrackInput.markAsFinished()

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

    private static func makeH264WriterInput(width: Int, height: Int) -> AVAssetWriterInput {
        let h264Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 12_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 15,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: h264Settings)
        input.expectsMediaDataInRealTime = false
        return input
    }

    // MARK: - Container Metadata Builder

    private static func buildContainerMetadataItems(
        assetIdentifier: String,
        extended: Bool
    ) -> [AVMetadataItem] {
        func makeItem(key: String, dataType: CFString, value: NSCopying & NSObjectProtocol) -> AVMutableMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.dataType = dataType as String
            item.value = value
            return item
        }

        if !extended {
            // 最純淨標準（與商業轉檔工具 intoLive 等一致，避免觸發原生相機陀螺儀交叉檢查）
            return [
                makeItem(
                    key: keyContentIdentifier,
                    dataType: kCMMetadataBaseDataType_UTF8,
                    value: assetIdentifier as NSString
                )
            ]
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let nowISO = isoFormatter.string(from: Date())

        return [
            makeItem(key: keyContentIdentifier, dataType: kCMMetadataBaseDataType_UTF8, value: assetIdentifier as NSString),
            makeItem(key: keyLivePhotoAuto, dataType: kCMMetadataBaseDataType_UInt8, value: NSNumber(value: UInt8(1))),
            makeItem(key: keyFullFrameRateIntent, dataType: kCMMetadataBaseDataType_SInt64, value: NSNumber(value: Int64(1))),
            makeItem(key: keyVitalityScore, dataType: kCMMetadataBaseDataType_Float32, value: NSNumber(value: Float(0.95))),
            makeItem(key: keyVitalityVersion, dataType: kCMMetadataBaseDataType_SInt64, value: NSNumber(value: Int64(4))),
            makeItem(key: keyMake, dataType: kCMMetadataBaseDataType_UTF8, value: "Apple" as NSString),
            makeItem(key: keyModel, dataType: kCMMetadataBaseDataType_UTF8, value: "iPhone" as NSString),
            makeItem(key: keySoftware, dataType: kCMMetadataBaseDataType_UTF8, value: "18.0" as NSString),
            makeItem(key: keyCreationDate, dataType: kCMMetadataBaseDataType_UTF8, value: nowISO as NSString)
        ]
    }

    // MARK: - Boxed Timed Metadata Builders

    private static func makeFullStillImageMetadataFormatDescription() throws -> CMMetadataFormatDescription {
        let specs: [NSDictionary] = [
            [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: "\(keySpaceQuickTimeMetadata)/\(keyStillImageTime)" as NSString,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: kCMMetadataBaseDataType_SInt8
            ],
            [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: "\(keySpaceQuickTimeMetadata)/\(keyStillImageTransform)" as NSString,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: kCMMetadataBaseDataType_PerspectiveTransformF64
            ],
            [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as NSString: "\(keySpaceQuickTimeMetadata)/\(keyStillImageRefDims)" as NSString,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as NSString: kCMMetadataBaseDataType_DimensionsF32
            ]
        ]

        var formatDesc: CMMetadataFormatDescription? = nil
        let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault,
            metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: specs as CFArray,
            formatDescriptionOut: &formatDesc
        )

        guard status == noErr, let validDesc = formatDesc else {
            throw WallpaperMakerError.metadataCreationFailed
        }
        return validDesc
    }

    private static func makeFullStillImageBoxedSampleBuffer(
        formatDescription: CMMetadataFormatDescription,
        presentationTime: CMTime,
        duration: CMTime,
        width: Float,
        height: Float
    ) -> CMSampleBuffer? {
        var payload = Data(capacity: 105)

        func appendUInt32BE(_ v: UInt32) {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { payload.append(contentsOf: $0) }
        }
        func appendFloat64BE(_ v: Double) {
            var be = v.bitPattern.bigEndian
            withUnsafeBytes(of: &be) { payload.append(contentsOf: $0) }
        }
        func appendFloat32BE(_ v: Float) {
            var be = v.bitPattern.bigEndian
            withUnsafeBytes(of: &be) { payload.append(contentsOf: $0) }
        }

        appendUInt32BE(9)
        appendUInt32BE(1)
        payload.append(0xFF)

        appendUInt32BE(80)
        appendUInt32BE(2)
        let identity3x3: [Double] = [
            1.0, 0.0, 0.0,
            0.0, 1.0, 0.0,
            0.0, 0.0, 1.0
        ]
        for element in identity3x3 {
            appendFloat64BE(element)
        }

        appendUInt32BE(16)
        appendUInt32BE(3)
        appendFloat32BE(width)
        appendFloat32BE(height)

        let byteCount = payload.count
        var blockBuffer: CMBlockBuffer? = nil
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let validBlock = blockBuffer else {
            return nil
        }

        let copyStatus = payload.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: validBlock,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer? = nil

        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: validBlock,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else {
            return nil
        }
        return sampleBuffer
    }

    private static func makeSimpleStillImageTimeAdaptor() throws -> (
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

    // MARK: - Async Sample Pumping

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
