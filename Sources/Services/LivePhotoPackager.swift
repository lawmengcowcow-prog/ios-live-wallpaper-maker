import AudioToolbox
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 將正規化後的短影片封裝為符合 iOS 17+ / 18+ / 26+ 鎖定畫面 PosterBoard 驗證規格的原生級 Live Photo（.heic + HEVC .mov）
enum LivePhotoPackager {

    struct LivePhotoPair {
        let assetIdentifier: String
        let pairedImageURL: URL
        let pairedVideoURL: URL
        let clipDurationSeconds: Double
        let keyFrameSeconds: Double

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

    /// 執行完整原生級 Live Photo (.heic + HEVC .mov + mebx 三軌) 轉換管線
    static func createLivePhotoPair(
        sourceURL: URL,
        startSeconds: Double,
        durationSeconds: Double,
        aspectPreset: TargetAspectPreset,
        scaleMode: ScaleFitMode,
        keyFrameAnchor: KeyFrameAnchor,
        enableMicroMotion: Bool = true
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
            ensureAudioTrack: true,
            enableMicroMotion: enableMicroMotion,
            injectNativeMotionTracks: true
        )
        defer { pipeline.cleanupTemporaryFiles() }

        let actualSeconds = CMTimeGetSeconds(pipeline.duration)
        guard actualSeconds >= VideoNormalizer.minLiveDuration - 0.05 else {
            throw WallpaperMakerError.videoTooShortForLivePhoto(max(0, actualSeconds))
        }

        let assetIdentifier = UUID().uuidString.uppercased()

        // 關鍵靜態幀時間點：確保前後皆保留至少 0.25 秒運動緩衝供鎖定畫面引擎展開過渡動畫
        let rawKeySeconds = actualSeconds * keyFrameAnchor.normalizedPosition
        let safeMargin = min(0.25, actualSeconds * 0.15)
        let safeKeySeconds = min(max(safeMargin, rawKeySeconds), max(safeMargin, actualSeconds - safeMargin))
        // 對齊 30fps 幀邊界，確保靜態圖與影片對應幀時間戳零誤差
        let alignedFrameIndex = round(safeKeySeconds * 30.0)
        let alignedKeySeconds = min(max(0.033, alignedFrameIndex / 30.0), max(0.033, actualSeconds - 0.066))
        let stillImageCMTime = CMTime(seconds: alignedKeySeconds, preferredTimescale: 600)

        // 1. 擷取與影片畫面 100% 像素對齊的封面影格，並以原生 HEIC 格式寫入 {MakerApple} Tag "17"
        let keyCGImage = try VideoNormalizer.extractNormalizedCGImage(
            composition: pipeline.composition,
            videoComposition: pipeline.videoComposition,
            at: stillImageCMTime
        )
        let pairedImageURL = try writeLivePhotoStillHEIC(
            cgImage: keyCGImage,
            assetIdentifier: assetIdentifier
        )

        // 2. 編碼含 vitality-score、HEVC 30fps 視訊軌、AAC 音訊軌、mebx 防手震穩定軌與空間對齊矩陣的 .mov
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
                keyFrameSeconds: alignedKeySeconds
            )
        } catch {
            try? FileManager.default.removeItem(at: pairedImageURL)
            throw error
        }
    }

    // MARK: - HEIC Still Image Packaging ({MakerApple} Tag "17")

    /// 重要：現代 iOS ImageIO 會忽略全新 JPEG 的 {MakerApple} 字典，必須使用原生 HEIC 容器才能將 Tag "17" 持久化！
    private static func writeLivePhotoStillHEIC(
        cgImage: CGImage,
        assetIdentifier: String
    ) throws -> URL {
        let heicURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("live_still_\(assetIdentifier).heic")
        if FileManager.default.fileExists(atPath: heicURL.path) {
            try? FileManager.default.removeItem(at: heicURL)
        }

        let targetUTI: CFString
        let finalURL: URL
        if let testDest = CGImageDestinationCreateWithURL(
            heicURL as CFURL,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) {
            _ = testDest
            targetUTI = UTType.heic.identifier as CFString
            finalURL = heicURL
        } else {
            targetUTI = UTType.jpeg.identifier as CFString
            finalURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("live_still_\(assetIdentifier).jpg")
        }

        if FileManager.default.fileExists(atPath: finalURL.path) {
            try? FileManager.default.removeItem(at: finalURL)
        }

        guard let destination = CGImageDestinationCreateWithURL(
            finalURL as CFURL,
            targetUTI,
            1,
            nil
        ) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        let exifFormatter = DateFormatter()
        exifFormatter.locale = Locale(identifier: "en_US_POSIX")
        exifFormatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let nowExif = exifFormatter.string(from: Date())
        let sysVer = awaitMainSystemVersionFallback()

        let makerAppleDict: [CFString: Any] = [
            "17" as CFString: assetIdentifier,
            "25" as CFString: 0
        ]
        let tiffDict: [CFString: Any] = [
            kCGImagePropertyTIFFMake: "Apple",
            kCGImagePropertyTIFFModel: "iPhone 15 Pro",
            kCGImagePropertyTIFFSoftware: sysVer,
            kCGImagePropertyTIFFDateTime: nowExif,
            kCGImagePropertyTIFFOrientation: 1
        ]
        let exifDict: [CFString: Any] = [
            kCGImagePropertyExifDateTimeOriginal: nowExif,
            kCGImagePropertyExifDateTimeDigitized: nowExif,
            kCGImagePropertyExifPixelXDimension: cgImage.width,
            kCGImagePropertyExifPixelYDimension: cgImage.height,
            kCGImagePropertyExifLensMake: "Apple"
        ]
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyTIFFDictionary: tiffDict,
            kCGImagePropertyExifDictionary: exifDict,
            kCGImagePropertyMakerAppleDictionary: makerAppleDict
        ]

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw WallpaperMakerError.imageEncodingFailed
        }

        return finalURL
    }

    private static func awaitMainSystemVersionFallback() -> String {
        "18.0"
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

        // A. 寫入完整原生容器層 QuickTime Metadata（包含 PosterBoard 必檢的活力分數與全幀率播放意圖）
        writer.metadata = buildContainerMetadataItems(assetIdentifier: assetIdentifier)

        // B. 設定視訊讀寫管線（優先採用原生 Live Photo 標準 HEVC hvc1 30fps，不支援時自動降級 H.264）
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

        let hevcSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: targetWidth,
            AVVideoHeightKey: targetHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 10_000_000,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
        ]
        var writerVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: hevcSettings)
        writerVideoInput.expectsMediaDataInRealTime = false

        if !writer.canAdd(writerVideoInput) {
            let h264Settings: [String: Any] = [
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
            writerVideoInput = AVAssetWriterInput(mediaType: .video, outputSettings: h264Settings)
            writerVideoInput.expectsMediaDataInRealTime = false
        }

        guard writer.canAdd(writerVideoInput) else {
            throw WallpaperMakerError.exportWriterFailed("無法建立 HEVC/H.264 視訊寫入管線。")
        }
        writer.add(writerVideoInput)

        // C. 設定音訊讀寫管線 (AAC Stereo 44.1kHz)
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

        // D1. 設定原生 mebx 防手震運動穩定軌無損 Passthrough (video-orientation + live-photo-info)
        let templateMetaTracks = (try? await composition.loadTracks(withMediaType: .metadata)) ?? []
        var passthroughMetaPairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)] = []

        for metaTrack in templateMetaTracks {
            let fds = (try? await metaTrack.load(.formatDescriptions)) ?? []
            guard let formatHint = fds.first else { continue }
            let metaReaderOut = AVAssetReaderTrackOutput(track: metaTrack, outputSettings: nil)
            metaReaderOut.alwaysCopiesSampleData = false
            let metaWriterIn = AVAssetWriterInput(
                mediaType: .metadata,
                outputSettings: nil,
                sourceFormatHint: formatHint
            )
            metaWriterIn.expectsMediaDataInRealTime = false

            if reader.canAdd(metaReaderOut) && writer.canAdd(metaWriterIn) {
                reader.add(metaReaderOut)
                writer.add(metaWriterIn)
                passthroughMetaPairs.append((output: metaReaderOut, input: metaWriterIn))
            }
        }

        // D2. 設定 still-image-time + live-photo-still-image-transform + reference-dimensions 三合一 mebx 軌道
        var fullTransformFormatDesc: CMMetadataFormatDescription? = try? makeFullStillImageMetadataFormatDescription()
        var stillTrackInput: AVAssetWriterInput
        var fallbackAdaptor: AVAssetWriterInputMetadataAdaptor? = nil

        if let validFullDesc = fullTransformFormatDesc {
            let input = AVAssetWriterInput(
                mediaType: .metadata,
                outputSettings: nil,
                sourceFormatHint: validFullDesc
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                stillTrackInput = input
                writer.add(stillTrackInput)
            } else {
                fullTransformFormatDesc = nil
                let (adaptor, fallbackInput) = try makeFallbackStillImageTimeAdaptor()
                stillTrackInput = fallbackInput
                fallbackAdaptor = adaptor
                guard writer.canAdd(stillTrackInput) else {
                    throw WallpaperMakerError.exportWriterFailed("無法加入 still-image-time 軌道。")
                }
                writer.add(stillTrackInput)
            }
        } else {
            let (adaptor, fallbackInput) = try makeFallbackStillImageTimeAdaptor()
            stillTrackInput = fallbackInput
            fallbackAdaptor = adaptor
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

        // 寫入關鍵定格幀時間與 3x3 單位空間對齊矩陣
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
        } else if let adaptor = fallbackAdaptor {
            let stillMarkerItem = AVMutableMetadataItem()
            stillMarkerItem.keySpace = .quickTimeMetadata
            stillMarkerItem.key = keyStillImageTime as NSString
            stillMarkerItem.dataType = kCMMetadataBaseDataType_SInt8 as String
            stillMarkerItem.value = NSNumber(value: Int8(-1))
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
            writerAudioInput: optionalWriterAudioInput,
            passthroughMetaPairs: passthroughMetaPairs
        )

        return movieURL
    }

    // MARK: - Container Metadata Builder

    private static func buildContainerMetadataItems(assetIdentifier: String) -> [AVMetadataItem] {
        func makeItem(key: String, dataType: CFString, value: NSCopying & NSObjectProtocol) -> AVMutableMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.dataType = dataType as String
            item.value = value
            return item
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
            makeItem(key: keyModel, dataType: kCMMetadataBaseDataType_UTF8, value: "iPhone 15 Pro" as NSString),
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

    /// 建立與真實 iOS 原生 Live Photo 100% 結構相同的 105-byte Boxed Metadata Sample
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

        // Box 1 (9B): still-image-time = 0xFF (-1)
        appendUInt32BE(9)
        appendUInt32BE(1)
        payload.append(0xFF)

        // Box 2 (80B): live-photo-still-image-transform = 3x3 Identity Float64 Matrix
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

        // Box 3 (16B): live-photo-still-image-transform-reference-dimensions = (width, height) Float32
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

    private static func makeFallbackStillImageTimeAdaptor() throws -> (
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
        writerAudioInput: AVAssetWriterInput?,
        passthroughMetaPairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)]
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

            for (idx, metaPair) in passthroughMetaPairs.enumerated() {
                let metaQueue = DispatchQueue(label: "com.localtools.livewallpaper.metaPump.\(idx)")
                var metaDone = false
                dispatchGroup.enter()
                metaPair.input.requestMediaDataWhenReady(on: metaQueue) {
                    if metaDone { return }
                    while metaPair.input.isReadyForMoreMediaData {
                        if reader.status == .reading, let sampleBuffer = metaPair.output.copyNextSampleBuffer() {
                            if !metaPair.input.append(sampleBuffer) {
                                metaDone = true
                                metaPair.input.markAsFinished()
                                dispatchGroup.leave()
                                return
                            }
                        } else {
                            metaDone = true
                            metaPair.input.markAsFinished()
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
