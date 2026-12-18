import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct HomeScreenFrameTab: View {
    let lockScreenVideoURL: URL?

    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var showingFileImporter = false

    @State private var videoURL: URL? = nil
    @State private var totalDuration: Double = 0
    @State private var selectedSeconds: Double = 0

    @State private var aspectPreset: TargetAspectPreset = .modernFullScreen
    @State private var scaleMode: ScaleFitMode = .aspectFill

    @State private var previewImage: UIImage? = nil
    @State private var previewTask: Task<Void, Never>? = nil

    @State private var isLoadingVideo = false
    @State private var isExporting = false
    @State private var statusMessage: String? = nil
    @State private var errorMessage: String? = nil

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    PhotosPicker(selection: $pickerItem, matching: .videos) {
                        Label("從相簿選影片 B", systemImage: "photo.stack")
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

                if let sharedURL = lockScreenVideoURL, sharedURL != videoURL {
                    Button {
                        Task {
                            try? await applyLoadedVideo(url: sharedURL)
                        }
                    } label: {
                        Label("直接沿用鎖定畫面的影片 A 抽幀", systemImage: "arrow.turn.down.right")
                    }
                }

                if isLoadingVideo {
                    HStack {
                        ProgressView()
                        Text("正在載入第二支影片…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("1. 選取主畫面背景影片（可與鎖定畫面不同）")
            } footer: {
                Text("因 iOS 系統底層限制主畫面僅支援靜態背景，此區可從另一支影片逐幀擷取直向高畫質背景，或批次抽 5 幀供 iOS「照片隨機顯示」輪播。")
            }

            if let currentURL = videoURL {
                Section("2. 直向即時預覽與逐幀微調") {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(Color.black.opacity(0.9))
                            .frame(height: 320)

                        if let img = previewImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(height: 304)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        } else {
                            ProgressView("正在渲染影格…")
                                .tint(.white)
                                .foregroundStyle(.white)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("擷取時間點")
                            Spacer()
                            Text(String(format: "%.2f 秒 / 共 %.2f 秒", selectedSeconds, totalDuration))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        if totalDuration > 0.05 {
                            Slider(value: $selectedSeconds, in: 0...totalDuration)
                                .onChange(of: selectedSeconds) { _, _ in
                                    scheduleFramePreview(for: currentURL)
                                }
                        }

                        HStack(spacing: 12) {
                            Button {
                                stepFrame(by: -1.0 / 30.0, url: currentURL)
                            } label: {
                                Label("前一幀 (-1f)", systemImage: "backward.frame.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                stepFrame(by: 1.0 / 30.0, url: currentURL)
                            } label: {
                                Label("後一幀 (+1f)", systemImage: "forward.frame.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                Section("3. 直向比例與裁切模式") {
                    Picker("目標解析度", selection: $aspectPreset) {
                        ForEach(TargetAspectPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .onChange(of: aspectPreset) { _, _ in
                        scheduleFramePreview(for: currentURL)
                    }

                    Picker("縮放模式", selection: $scaleMode) {
                        ForEach(ScaleFitMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .onChange(of: scaleMode) { _, _ in
                        scheduleFramePreview(for: currentURL)
                    }
                }

                Section("4. 匯出至相簿") {
                    Button {
                        Task {
                            await exportSingleFrame(from: currentURL)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if isExporting {
                                ProgressView()
                                    .padding(.trailing, 8)
                                Text("正在處理高畫質影像…")
                            } else {
                                Image(systemName: "square.and.arrow.down")
                                Text("匯出當前影格為主畫面桌布")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isExporting)

                    Button {
                        Task {
                            await exportBatchFramesForPhotoShuffle(from: currentURL, count: 5)
                        }
                    } label: {
                        HStack {
                            Spacer()
                            Image(systemName: "sparkles.rectangle.stack")
                            Text("均勻抽取 5 張影格（供 iOS 照片隨機顯示輪播）")
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .disabled(isExporting)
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
        }
        .navigationTitle("主畫面 (背景)")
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
                .appendingPathComponent("imported_home_\(UUID().uuidString).\(ext)")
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
        previewTask?.cancel()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let cmDuration = try await asset.load(.duration)
        let seconds = max(0, CMTimeGetSeconds(cmDuration))

        videoURL = url
        totalDuration = seconds
        selectedSeconds = min(seconds * 0.5, max(0, seconds - 0.05))
        previewImage = nil
        scheduleFramePreview(for: url, immediate: true)
    }

    private func stepFrame(by delta: Double, url: URL) {
        let maxTime = max(0, totalDuration - 0.02)
        selectedSeconds = min(max(0, selectedSeconds + delta), maxTime)
        scheduleFramePreview(for: url, immediate: true)
    }

    private func scheduleFramePreview(for url: URL, immediate: Bool = false) {
        previewTask?.cancel()
        let targetTime = selectedSeconds
        let currentAspect = aspectPreset
        let currentScale = scaleMode

        previewTask = Task {
            if !immediate {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            if Task.isCancelled { return }
            do {
                let cgImg = try await VideoNormalizer.extractHomeScreenFrame(
                    sourceURL: url,
                    atSeconds: targetTime,
                    aspectPreset: currentAspect,
                    scaleMode: currentScale
                )
                if Task.isCancelled { return }
                let uiImg = UIImage(cgImage: cgImg)
                await MainActor.run {
                    self.previewImage = uiImg
                }
            } catch {
                // 拖曳期間忽略被中斷的抽幀錯誤
            }
        }
    }

    @MainActor
    private func exportSingleFrame(from url: URL) async {
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        defer { isExporting = false }

        do {
            let cgImage = try await VideoNormalizer.extractHomeScreenFrame(
                sourceURL: url,
                atSeconds: selectedSeconds,
                aspectPreset: aspectPreset,
                scaleMode: scaleMode
            )
            let tempJPG = try VideoNormalizer.writeHighQualityJPEG(cgImage: cgImage)
            defer { try? FileManager.default.removeItem(at: tempJPG) }

            try await PhotoLibrarySaver.saveStaticWallpaperToLibrary(imageURL: tempJPG)
            previewImage = UIImage(cgImage: cgImage)
            statusMessage = String(
                format: "已匯出第 %.2f 秒的高畫質主畫面桌布至相簿！設定背景圖片時點選「自訂主畫面」即可套用。",
                selectedSeconds
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func exportBatchFramesForPhotoShuffle(from url: URL, count: Int) async {
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        defer { isExporting = false }

        do {
            let safeTotal = max(0.2, totalDuration)
            var savedCount = 0

            for index in 0..<count {
                let ratio = Double(index) / Double(max(1, count - 1))
                let timestamp = min(max(0.02, safeTotal * 0.08 + safeTotal * 0.84 * ratio), max(0.02, safeTotal - 0.05))
                let cgImage = try await VideoNormalizer.extractHomeScreenFrame(
                    sourceURL: url,
                    atSeconds: timestamp,
                    aspectPreset: aspectPreset,
                    scaleMode: scaleMode
                )
                let tempJPG = try VideoNormalizer.writeHighQualityJPEG(cgImage: cgImage)
                defer { try? FileManager.default.removeItem(at: tempJPG) }

                try await PhotoLibrarySaver.saveStaticWallpaperToLibrary(imageURL: tempJPG)
                savedCount += 1
            }

            statusMessage = "已均勻匯出 \(savedCount) 張高畫質直向桌布至相簿！可於 iOS 背景圖片新增「照片隨機顯示」實現自動輪播。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
