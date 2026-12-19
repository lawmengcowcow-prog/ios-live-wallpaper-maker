import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LockScreenVideoTab: View {
    @Binding var exportedSourceVideoURL: URL?

    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var probeLivePhotoItem: PhotosPickerItem? = nil
    @State private var showingFileImporter = false

    @State private var videoURL: URL? = nil
    @State private var totalDuration: Double = 0
    @State private var startSeconds: Double = 0
    @State private var clipDuration: Double = 2.0

    @State private var aspectPreset: TargetAspectPreset = .deviceNativeScreen
    @State private var packagingProfile: PackagingProfile = .cleanHEVC
    @State private var scaleMode: ScaleFitMode = .aspectFill
    @State private var keyFrameAnchor: KeyFrameAnchor = .middle
    @State private var enableMicroMotion: Bool = false

    @State private var player: AVPlayer? = nil
    @State private var previewStopTask: Task<Void, Never>? = nil

    @State private var isLoadingVideo = false
    @State private var isExporting = false
    @State private var isProbingNative = false
    @State private var statusMessage: String? = nil
    @State private var errorMessage: String? = nil
    @State private var diagnosticReport: String? = nil
    @State private var lastSavedAssetID: String? = nil
    @State private var isCheckingLibrary = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    PhotosPicker(selection: $pickerItem, matching: .videos) {
                        Label("從相簿選影片 A", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        showingFileImporter = true
                    } label: {
                        Label("從檔案匯入", systemImage: "folder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 4)

                PhotosPicker(
                    selection: $probeLivePhotoItem,
                    matching: .livePhotos,
                    photoLibrary: .shared()
                ) {
                    HStack {
                        if isProbingNative {
                            ProgressView()
                                .padding(.trailing, 6)
                        }
                        Label("探針：讀取一張「原廠拍的能動原況照片」結構", systemImage: "stethoscope")
                            .font(.footnote)
                    }
                }

                if isLoadingVideo {
                    HStack {
                        ProgressView()
                        Text("正在載入影片資訊…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("1. 選取鎖定畫面影片（V3 零誤差同步・無陀螺儀衝突版）")
            } footer: {
                Text("V3 已拔除 V2 會跟畫面衝突的假陀螺儀軌，並改為「先編完 MOV 再直接從該 MOV 解出完全相同幀存為 HEIC」，預設對齊本機螢幕 1:1 物理像素與 2.0 秒黃金長度。")
            }

            if let currentURL = videoURL {
                if totalDuration < VideoNormalizer.minLiveDuration {
                    Section {
                        Label(
                            String(format: "此影片僅 %.2f 秒，低於 iOS 鎖定畫面動態下限 (1.5 秒)，請改選更長的影片。", totalDuration),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.red)
                        .font(.subheadline)
                    }
                } else {
                    Section("2. 預覽與裁切黃金秒數 (推薦 1.8 ~ 2.2s)") {
                        if let activePlayer = player {
                            VideoPlayer(player: activePlayer)
                                .frame(height: 260)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Button {
                            previewSelectedRange()
                        } label: {
                            Label(
                                String(format: "模擬喚醒播放區間 (%.1fs → %.1fs)", startSeconds, startSeconds + clipDuration),
                                systemImage: "play.circle.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("動態持續秒數")
                                Spacer()
                                Text(String(format: "%.1f 秒", clipDuration))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            let maxAllowedClip = min(VideoNormalizer.maxLiveDuration, totalDuration)
                            if maxAllowedClip > VideoNormalizer.minLiveDuration + 0.05 {
                                Slider(
                                    value: $clipDuration,
                                    in: VideoNormalizer.minLiveDuration...maxAllowedClip,
                                    step: 0.1
                                )
                                .onChange(of: clipDuration) { _, newClip in
                                    let maxStart = max(0, totalDuration - newClip)
                                    if startSeconds > maxStart {
                                        startSeconds = maxStart
                                    }
                                }
                            }
                        }

                        let maxStart = max(0, totalDuration - clipDuration)
                        if maxStart > 0.05 {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("起始時間點")
                                    Spacer()
                                    Text(String(format: "%.1f 秒 / 共 %.1f 秒", startSeconds, totalDuration))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $startSeconds, in: 0...maxStart, step: 0.1)
                                    .onChange(of: startSeconds) { _, newStart in
                                        seekPlayer(to: newStart)
                                    }
                            }
                        }
                    }

                    Section("3. 螢幕像素對齊與封裝策略") {
                        Picker("目標解析度", selection: $aspectPreset) {
                            ForEach(TargetAspectPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }

                        Picker("封裝核心", selection: $packagingProfile) {
                            ForEach(PackagingProfile.allCases) { prof in
                                Text(prof.title).tag(prof)
                            }
                        }

                        Picker("縮放模式", selection: $scaleMode) {
                            ForEach(ScaleFitMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }

                        Picker("封面定格幀", selection: $keyFrameAnchor) {
                            ForEach(KeyFrameAnchor.allCases) { anchor in
                                Text(anchor.title).tag(anchor)
                            }
                        }

                        Toggle("仿手持微運鏡 (3% 平滑推鏡)", isOn: $enableMicroMotion)
                    }

                    Section("4. 匯出至系統相簿") {
                        Button {
                            Task {
                                await exportLivePhoto(from: currentURL)
                            }
                        } label: {
                            HStack {
                                Spacer()
                                if isExporting {
                                    ProgressView()
                                        .padding(.trailing, 8)
                                    Text("正在編碼與同步抽幀…")
                                } else {
                                    Image(systemName: "livephoto")
                                    Text("依上方設定匯出 Live Photo")
                                        .fontWeight(.semibold)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                        .disabled(isExporting)

                        Button {
                            Task {
                                await exportFourVariantsBatch(from: currentURL)
                            }
                        } label: {
                            HStack {
                                Spacer()
                                Image(systemName: "square.stack.3d.up.fill")
                                Text("一鍵匯出 4 種規格組合（找出本機通過配方）")
                                    .font(.subheadline)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                        .disabled(isExporting)
                    }
                }
            }

            if let success = statusMessage {
                Section {
                    Label(success, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.subheadline)
                }
            }

            if let err = errorMessage {
                Section {
                    Label(err, systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                }
            }

            if let report = diagnosticReport {
                Section("診斷與探針報告") {
                    Text(report)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)

                    if let id = lastSavedAssetID {
                        Button {
                            Task {
                                isCheckingLibrary = true
                                let libReport = await LivePhotoDiagnostics.libraryReport(localIdentifier: id)
                                diagnosticReport = report + "\n\n" + libReport
                                isCheckingLibrary = false
                            }
                        } label: {
                            if isCheckingLibrary {
                                ProgressView()
                            } else {
                                Label("讀回檢查相簿內實際儲存版本", systemImage: "magnifyingglass")
                            }
                        }
                        .disabled(isCheckingLibrary)
                    }

                    Button {
                        UIPasteboard.general.string = report
                    } label: {
                        Label("複製報告文字", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .navigationTitle("鎖定畫面 (Live V3)")
        .onChange(of: pickerItem) { _, newItem in
            guard let item = newItem else { return }
            Task {
                await loadFromPhotosPicker(item)
            }
        }
        .onChange(of: probeLivePhotoItem) { _, newProbe in
            guard let item = newProbe else { return }
            Task {
                await inspectNativeLivePhoto(item)
            }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.movie],
            allowsMultipleSelection: false
        ) { result in
            Task {
                await loadFromFileImporter(result)
            }
        }
    }

    // MARK: - Actions

    @MainActor
    private func inspectNativeLivePhoto(_ item: PhotosPickerItem) async {
        isProbingNative = true
        errorMessage = nil
        statusMessage = nil
        defer { isProbingNative = false }

        guard let localID = item.itemIdentifier else {
            errorMessage = "無法取得所選原況照片的相簿識別碼，請確認相簿權限已允許存取照片。"
            return
        }
        let report = await LivePhotoDiagnostics.libraryReport(localIdentifier: localID)
        diagnosticReport = "=== 原廠／參考原況照片真實結構探針 ===\nlocalID: \(localID)\n" + report
        statusMessage = "已成功讀取參考原況照片底層結構！請滑到最下方點擊「複製報告文字」貼回對話。"
    }

    private func loadFromPhotosPicker(_ item: PhotosPickerItem) async {
        isLoadingVideo = true
        errorMessage = nil
        statusMessage = nil
        diagnosticReport = nil
        defer { isLoadingVideo = false }

        do {
            guard let picked = try await item.loadTransferable(type: PickedMovie.self) else {
                errorMessage = "無法從相簿讀取該影片檔案。"
                return
            }
            try await applyLoadedVideo(url: picked.url)
        } catch {
            errorMessage = "載入相簿影片失敗：\(error.localizedDescription)"
        }
    }

    private func loadFromFileImporter(_ result: Result<[URL], Error>) async {
        isLoadingVideo = true
        errorMessage = nil
        statusMessage = nil
        diagnosticReport = nil
        defer { isLoadingVideo = false }

        do {
            let urls = try result.get()
            guard let selectedURL = urls.first else { return }
            guard selectedURL.startAccessingSecurityScopedResource() else {
                throw WallpaperMakerError.securityScopedAccessFailed
            }
            defer { selectedURL.stopAccessingSecurityScopedResource() }

            let ext = selectedURL.pathExtension.isEmpty ? "mov" : selectedURL.pathExtension
            let localCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("imported_lock_\(UUID().uuidString).\(ext)")
            if FileManager.default.fileExists(atPath: localCopy.path) {
                try? FileManager.default.removeItem(at: localCopy)
            }
            try FileManager.default.copyItem(at: selectedURL, to: localCopy)
            try await applyLoadedVideo(url: localCopy)
        } catch {
            errorMessage = "匯入檔案失敗：\(error.localizedDescription)"
        }
    }

    @MainActor
    private func applyLoadedVideo(url: URL) async throws {
        previewStopTask?.cancel()
        player?.pause()

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let cmDuration = try await asset.load(.duration)
        let seconds = max(0, CMTimeGetSeconds(cmDuration))

        videoURL = url
        exportedSourceVideoURL = url
        totalDuration = seconds
        startSeconds = 0
        clipDuration = min(2.0, max(VideoNormalizer.minLiveDuration, min(VideoNormalizer.maxLiveDuration, seconds)))
        player = AVPlayer(url: url)
    }

    private func seekPlayer(to seconds: Double) {
        previewStopTask?.cancel()
        player?.pause()
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func previewSelectedRange() {
        guard let activePlayer = player else { return }
        previewStopTask?.cancel()

        let start = CMTime(seconds: startSeconds, preferredTimescale: 600)
        let durationToPlay = clipDuration
        activePlayer.pause()
        activePlayer.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            activePlayer.play()
        }

        previewStopTask = Task {
            let nanos = UInt64(max(0.2, durationToPlay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            if !Task.isCancelled {
                await MainActor.run {
                    activePlayer.pause()
                }
            }
        }
    }

    @MainActor
    private func exportLivePhoto(from url: URL) async {
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        diagnosticReport = nil
        previewStopTask?.cancel()
        player?.pause()
        defer { isExporting = false }

        do {
            let pair = try await LivePhotoPackager.createLivePhotoPair(
                sourceURL: url,
                startSeconds: startSeconds,
                durationSeconds: clipDuration,
                aspectPreset: aspectPreset,
                scaleMode: scaleMode,
                keyFrameAnchor: keyFrameAnchor,
                enableMicroMotion: enableMicroMotion,
                profile: packagingProfile
            )
            defer { pair.cleanupTemporaryFiles() }

            let report = await LivePhotoDiagnostics.fileReport(pair: pair)
            let savedID = try await PhotoLibrarySaver.saveLivePhotoToLibrary(pair: pair)
            diagnosticReport = report
            lastSavedAssetID = savedID

            let shortID = String(pair.assetIdentifier.prefix(8))
            statusMessage = String(
                format: "V3 已存入相簿！[%@ / %.2fs / ID: %@]",
                pair.profileLabel,
                pair.clipDurationSeconds,
                shortID
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// 一次產出 4 種無假陀螺儀衝突的乾淨變體存入相簿，讓使用者直接在背景設定測試哪一張點亮動態
    @MainActor
    private func exportFourVariantsBatch(from url: URL) async {
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        diagnosticReport = nil
        previewStopTask?.cancel()
        player?.pause()
        defer { isExporting = false }

        let testDuration = min(1.8, max(VideoNormalizer.minLiveDuration, totalDuration - startSeconds))
        let specs: [(String, TargetAspectPreset, PackagingProfile)] = [
            ("1號: 螢幕1:1像素 + 純淨HEVC", .deviceNativeScreen, .cleanHEVC),
            ("2號: 螢幕1:1像素 + 純淨H264", .deviceNativeScreen, .cleanH264),
            ("3號: 1080x1920 + 純淨HEVC", .standardPortrait, .cleanHEVC),
            ("4號: 螢幕1:1像素 + HEVC活力標籤", .deviceNativeScreen, .vitalityHEVC)
        ]

        var logs: [String] = ["=== 4 種規格批次匯出順序（相簿倒數第4張→最後1張）==="]
        do {
            for (label, preset, prof) in specs {
                let pair = try await LivePhotoPackager.createLivePhotoPair(
                    sourceURL: url,
                    startSeconds: startSeconds,
                    durationSeconds: testDuration,
                    aspectPreset: preset,
                    scaleMode: .aspectFill,
                    keyFrameAnchor: .middle,
                    enableMicroMotion: enableMicroMotion,
                    profile: prof
                )
                defer { pair.cleanupTemporaryFiles() }
                let savedID = try await PhotoLibrarySaver.saveLivePhotoToLibrary(pair: pair)
                lastSavedAssetID = savedID
                logs.append("\(label) -> ID前8碼: \(pair.assetIdentifier.prefix(8)) (\(pair.profileLabel))")
            }
            diagnosticReport = logs.joined(separator: "\n")
            statusMessage = "已一次匯出 4 張不同規格 Live Photo 至相簿（倒數 4 張）！請依序在背景圖片點選測試哪一張可開啟動態。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
