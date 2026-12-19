import AVFoundation
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LockScreenVideoTab: View {
    @Binding var exportedSourceVideoURL: URL?

    // 預設自動預填使用者剛用探針測過的本機原廠母片 IMG_4562，若仍在相簿內即可直接免重選！
    @AppStorage("savedDonorLivePhotoLocalID") private var donorLocalID: String = "DAD0F4DE-07ED-4CC4-B339-68034BD433DD/L0/001"
    @State private var donorStatusText: String = "尚未驗證母片"
    @State private var isDonorValid: Bool = false

    @State private var donorPickerItem: PhotosPickerItem? = nil
    @State private var pickerItem: PhotosPickerItem? = nil
    @State private var showingFileImporter = false

    @State private var videoURL: URL? = nil
    @State private var totalDuration: Double = 0
    @State private var startSeconds: Double = 0
    @State private var clipDuration: Double = 3.0

    @State private var framingStyle: DonorLivePhotoGrafter.FramingStyle = .lockScreenSafeCenter
    @State private var enableMicroMotion: Bool = false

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
            // MARK: - Section 1: 本機原廠原況母片殼綁定
            Section {
                HStack {
                    Image(systemName: isDonorValid ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(isDonorValid ? .green : .orange)
                    Text(donorStatusText)
                        .font(.subheadline)
                }

                PhotosPicker(
                    selection: $donorPickerItem,
                    matching: .livePhotos,
                    photoLibrary: .shared()
                ) {
                    Label(
                        isDonorValid ? "更換另一張原廠原況母片" : "選取一張本機原廠拍的原況照片（必選一次）",
                        systemImage: "camera.aperture"
                    )
                }
            } header: {
                Text("1. 本機 iOS 27 原廠母片殼（只需綁定一次）")
            } footer: {
                Text("iOS 27.2.1 強制檢驗同機全部 61 個 MakerApple 欄位、橫向 4:3 (Orientation 6) 感測器幾何、lpcm 音軌與本機 3 條 mebx 穩定軌。綁定一張原廠相機拍的原況照片（如 IMG_4562）即可 100% 無損借殼。")
            }

            // MARK: - Section 2: 選取要轉換的目標影片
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
                Text("2. 選取要變成動態鎖屏的影片")
            }

            // MARK: - Section 3 & 4: 裁切與借殼匯出
            if let currentURL = videoURL {
                if totalDuration < 1.2 {
                    Section {
                        Label(
                            String(format: "此影片僅 %.2f 秒，過短無法轉換，請選取至少 1.5 秒以上的影片。", totalDuration),
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.red)
                        .font(.subheadline)
                    }
                } else {
                    Section("3. 預覽與選取片段（自動微縮放對齊母片 3.0s 時間軸）") {
                        if let activePlayer = player {
                            VideoPlayer(player: activePlayer)
                                .frame(height: 250)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Button {
                            previewSelectedRange()
                        } label: {
                            Label(
                                String(format: "預覽所選片段 (%.1fs → %.1fs)", startSeconds, startSeconds + clipDuration),
                                systemImage: "play.circle.fill"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        let maxAllowedClip = min(3.2, totalDuration)
                        if maxAllowedClip > 1.55 {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("擷取片長")
                                    Spacer()
                                    Text(String(format: "%.1f 秒", clipDuration))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                Slider(value: $clipDuration, in: 1.5...maxAllowedClip, step: 0.1)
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

                        Picker("構圖模式", selection: $framingStyle) {
                            ForEach(DonorLivePhotoGrafter.FramingStyle.allCases) { style in
                                Text(style.title).tag(style)
                            }
                        }

                        Toggle("仿手持微運鏡 (3% 平滑推鏡)", isOn: $enableMicroMotion)
                    }

                    Section("4. 執行 iOS 27 母片借殼匯出") {
                        Button {
                            Task {
                                await exportBothGraftedStyles(from: currentURL)
                            }
                        } label: {
                            HStack {
                                Spacer()
                                if isExporting {
                                    ProgressView()
                                        .padding(.trailing, 8)
                                    Text("正在移植 61 欄 MakerApple 與本機 mebx…")
                                } else {
                                    Image(systemName: "wand.and.stars")
                                    Text("一鍵借殼匯出（同時產出中央滿版＋全幅填滿 2 張）")
                                        .fontWeight(.semibold)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 6)
                        }
                        .disabled(isExporting || !isDonorValid)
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
                Section("V4 借殼驗證報告") {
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
        .navigationTitle("鎖定畫面 (Live V4)")
        .task {
            await refreshDonorStatus()
        }
        .onChange(of: donorPickerItem) { _, newDonor in
            guard let item = newDonor else { return }
            if let localID = item.itemIdentifier {
                donorLocalID = localID
                Task {
                    await refreshDonorStatus()
                }
            } else {
                errorMessage = "無法取得所選原況母片的識別碼，請確認已在系統設定允許本 App 存取照片。"
            }
        }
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

    // MARK: - Donor Validation

    @MainActor
    private func refreshDonorStatus() async {
        let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            isDonorValid = false
            donorStatusText = "請先允許「所有照片」存取權限以讀取本機原廠母片"
            return
        }

        guard !donorLocalID.isEmpty else {
            isDonorValid = false
            donorStatusText = "尚未綁定母片，請點擊下方選取一張原廠拍的原況照片"
            return
        }

        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: [donorLocalID], options: nil)
        guard let asset = fetch.firstObject, asset.mediaSubtypes.contains(.photoLive) else {
            isDonorValid = false
            donorStatusText = "找不到預設母片，請點擊下方選取剛才拍的 IMG_4562 原況照片"
            return
        }

        let res = PHAssetResource.assetResources(for: asset)
        let fname = res.first(where: { $0.type == .photo })?.originalFilename ?? "原廠LivePhoto"
        isDonorValid = true
        donorStatusText = "已綁定本機母片：\(fname) (\(asset.pixelWidth)×\(asset.pixelHeight))"
    }

    // MARK: - Video Loading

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
        clipDuration = min(3.0, max(1.5, seconds))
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

    // MARK: - Grafting Export

    @MainActor
    private func exportBothGraftedStyles(from url: URL) async {
        isExporting = true
        errorMessage = nil
        statusMessage = nil
        diagnosticReport = nil
        previewStopTask?.cancel()
        player?.pause()
        defer { isExporting = false }

        do {
            var reports: [String] = []
            let styles: [(String, DonorLivePhotoGrafter.FramingStyle)] = [
                ("【倒數第 2 張】鎖屏中央無損滿版 (9:16 完整保留)", .lockScreenSafeCenter),
                ("【最後第 1 張】3:4 母片全幅填滿", .fullSensorFill)
            ]

            for (idx, entry) in styles.enumerated() {
                let pair = try await DonorLivePhotoGrafter.graftVideoIntoDonorShell(
                    donorLocalIdentifier: donorLocalID,
                    sourceVideoURL: url,
                    sourceStartSeconds: startSeconds,
                    requestedClipSeconds: clipDuration,
                    framingStyle: entry.1,
                    enableMicroMotion: enableMicroMotion
                )
                defer { pair.cleanupTemporaryFiles() }

                if idx == 0 {
                    let rep = await LivePhotoDiagnostics.fileReport(pair: pair)
                    reports.append(entry.0 + "\n" + rep)
                } else {
                    reports.append("\(entry.0) -> 配對 ID: \(pair.assetIdentifier)")
                }

                let savedID = try await PhotoLibrarySaver.saveLivePhotoToLibrary(pair: pair)
                lastSavedAssetID = savedID
            }

            diagnosticReport = reports.joined(separator: "\n\n")
            statusMessage = "V4 母片借殼成功！已在相簿存入 2 張（倒數第 2 張為 9:16 中央完整版，最後 1 張為 3:4 填滿版），請至「設定 > 背景圖片」套用測試！"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
