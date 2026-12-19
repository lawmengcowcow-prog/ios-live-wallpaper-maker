import AVFoundation
import AVKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LockScreenVideoTab: View {
    @Binding var exportedSourceVideoURL: URL?

    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var showingFileImporter = false

    @State private var videoURL: URL? = nil
    @State private var totalDuration: Double = 0
    @State private var startSeconds: Double = 0
    @State private var clipDuration: Double = 2.7

    @State private var aspectPreset: TargetAspectPreset = .standardPortrait
    @State private var scaleMode: ScaleFitMode = .aspectFill
    @State private var keyFrameAnchor: KeyFrameAnchor = .middle
    @State private var enableMicroMotion: Bool = true

    @State private var player: AVPlayer? = nil
    @State private var previewStopTask: Task<Void, Never>? = nil

    @State private var isLoadingVideo = false
    @State private var isExporting = false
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

                if isLoadingVideo {
                    HStack {
                        ProgressView()
                        Text("正在載入影片資訊…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("1. 選取鎖定畫面影片（V2 原生 HEIC + HEVC 引擎）")
            } footer: {
                Text("注意：若影片中間有「瞬間白光閃爍」或「硬切變身（Jump Cut）」，請在下方裁切滑桿避開跳切瞬間，選取連續運動的 2.0 ~ 2.8 秒段落，以免遭 iOS 光流演算法攔截。")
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
                    Section("2. 預覽與裁切黃金秒數 (2.0 ~ 3.0s)") {
                        if let activePlayer = player {
                            VideoPlayer(player: activePlayer)
                                .frame(height: 280)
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

                    Section {
                        Picker("目標解析度", selection: $aspectPreset) {
                            ForEach(TargetAspectPreset.allCases) { preset in
                                Text(preset.title).tag(preset)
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

                        Toggle("仿手持微運鏡（防靜態背景遭拒）", isOn: $enableMicroMotion)
                    } header: {
                        Text("3. 鎖定畫面動態相容性強化")
                    } footer: {
                        Text("「仿手持微運鏡」會施加 3% 極平滑呼吸推鏡，解決插畫／特效動畫因背景像素完全靜止而被 iOS 判定無動態效果的問題。")
                    }

                    Section {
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
                                    Text("正在編碼原生 HEIC + HEVC 與穩定軌…")
                                } else {
                                    Image(systemName: "livephoto")
                                    Text("轉為原生級 Live Photo 並存入相簿")
                                        .fontWeight(.semibold)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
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
                Section("匯出自我驗證報告") {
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
                        Label("複製驗證報告", systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .navigationTitle("鎖定畫面 (Live V2)")
        .onChange(of: pickerItem) { _, newItem in
            guard let item = newItem else { return }
            Task {
                await loadFromPhotosPicker(item)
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
        clipDuration = min(2.7, max(VideoNormalizer.minLiveDuration, min(VideoNormalizer.maxLiveDuration, seconds)))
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
                enableMicroMotion: enableMicroMotion
            )
            defer { pair.cleanupTemporaryFiles() }

            let report = await LivePhotoDiagnostics.fileReport(pair: pair)
            let savedID = try await PhotoLibrarySaver.saveLivePhotoToLibrary(pair: pair)
            diagnosticReport = report
            lastSavedAssetID = savedID

            let shortID = String(pair.assetIdentifier.prefix(8))
            statusMessage = String(
                format: "V2 原生級 HEIC+HEVC Live Photo 已存入相簿！（%.2fs / 定格 %.2fs / ID: %@）請至「設定 > 背景圖片」套用這張最新匯出的項目。",
                pair.clipDurationSeconds,
                pair.keyFrameSeconds,
                shortID
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
