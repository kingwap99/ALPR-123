// 掃描頁（規格 §8）。狀態一定要用文字講清楚，因為「何時算一筆」是自動快門模式最大的不信任來源。
import AVFoundation
import SwiftUI
import WhoseCarKit

struct ScannerView: View {
    @Bindable var model: ScanViewModel

    /// `$model.settings.x` cannot be projected: `settings` is a `let` on the view model, so
    /// SwiftUI has no writable key path to build. Bind straight through the `AppSettings`
    /// instance (which is `@Observable`) instead.
    private func setting<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: keyPath] },
                set: { model.settings[keyPath: keyPath] = $0 })
    }

    var body: some View {
        NavigationStack {
            ZStack {
                CameraPreview(session: model.camera.session)
                    .ignoresSafeArea()

                OverlayBoxesView(boxes: model.overlayBoxes, frameSize: model.frameSize)
                    .allowsHitTesting(false)

                VStack {
                    PhaseChip(phase: model.phase, sharpness: model.lastSharpness)
                        .padding(.top, 8)
                    // §8.1「最近 5 筆」：讓人在按快門前後都看得到剛存了什麼，
                    // 不用跳到紀錄頁再跳回來（那是會讓人不願用這個功能的那種摩擦）。
                    RecentWatermark(lines: model.recentWatermark())
                    Spacer()
                    if let lock = model.lastLock {
                        LockToast(lock: lock, canRevoke: lock.revocableUntil > Date()) {
                            Task { await model.revokeLastLock() }
                        }
                    }
                    if let message = model.statusMessage {
                        Text(message)
                            .font(.footnote).foregroundStyle(.white)
                            .padding(8).background(.ultraThinMaterial, in: Capsule())
                    }
                    HStack {
                        Button {
                            Task { await model.shutter() }
                        } label: {
                            Image(systemName: "camera.circle.fill").font(.system(size: 68))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color.accentColor)
                        }
                        .accessibilityLabel("快門：跳過投票直接辨識")
                    }
                    .padding(.bottom, 18)
                }
            }
            .navigationTitle("誰的車")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle("自動入庫", isOn: setting(\.autoLockEnabled))
                        Toggle("顯示所有文字框", isOn: setting(\.showAllBoxes))
                        Toggle("掃描用 .fast", isOn: setting(\.fastScan))
                            .onChange(of: model.settings.fastScan) { _, _ in model.applyEnginePreference() }
                    } label: { Image(systemName: "slider.horizontal.3") }
                }
            }
            .task { await model.start() }
            .onDisappear { model.stop() }
        }
    }
}

struct PhaseChip: View {
    let phase: ScanPhase
    let sharpness: Double

    var body: some View {
        Text(text)
            .font(.callout.monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(color.opacity(0.85), in: Capsule())
    }

    private var text: String {
        switch phase {
        case .searching: return "搜尋車牌中…"
        case .aligning(let reason):
            switch reason {
            case .tooSmall: return "太遠，靠近一點"
            case .tooBlurry: return "對不上焦（清晰度 \(Int(sharpness * 100))%）"
            case .lowConfidence: return "再穩一下，信心度不足"
            }
        case .reading(let accepted, let needed): return "辨識中 \(accepted)/\(needed)"
        }
    }

    private var color: Color {
        switch phase {
        case .searching: return .gray
        case .aligning: return .orange
        case .reading: return .blue
        }
    }
}

/// 掃描頁左上角的最近幾筆。空的時候整塊不畫 —— 蓋著取景框的「尚無紀錄」是純干擾。
struct RecentWatermark: View {
    let lines: [String]

    var body: some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("最近").font(.caption2).foregroundStyle(.white.opacity(0.7))
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced()).foregroundStyle(.white)
                        .lineLimit(1)
                }
            }
            .padding(8)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .accessibilityIdentifier("recentWatermark")
        }
    }
}

struct OverlayBoxesView: View {
    let boxes: [ScanViewModel.OverlayBox]
    /// Pixel size of the sample buffer the boxes came from.  Hardcoding 1280x720 silently
    /// misplaces every box the moment the session picks another size (and it made the boxes
    /// look ~2% off even at 720p, because the old constant said 1264).
    var frameSize: CGSize = CGSize(width: 1280, height: 720)

    var body: some View {
        GeometryReader { proxy in
            // The preview layer is aspect-fill, so overlay coordinates need the same crop.
            let size = max(frameSize.width, 1)
            let height = max(frameSize.height, 1)
            let scale = max(proxy.size.width / size, proxy.size.height / height)
            let offsetX = (proxy.size.width - size * scale) / 2
            let offsetY = (proxy.size.height - height * scale) / 2
            ForEach(boxes) { box in
                Rectangle()
                    .border(box.accepted ? .green : .yellow, width: 2)
                    .overlay(alignment: .topLeading) {
                        Text(box.label)
                            .font(.caption2.monospaced()).foregroundStyle(.white)
                            .padding(2).background(.black.opacity(0.6))
                    }
                    .frame(width: max(20, box.rect.width * scale), height: max(12, box.rect.height * scale))
                    .position(x: offsetX + (box.rect.minX + box.rect.width / 2) * scale,
                              y: offsetY + (box.rect.minY + box.rect.height / 2) * scale)
            }
        }
    }
}

struct LockToast: View {
    let lock: ScanViewModel.LockedInfo
    let canRevoke: Bool
    let revoke: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(lock.plate).font(.title3.bold().monospaced())
                Text("\(lock.kindLabel)　信心度 \(Int(lock.confidence * 100))%")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if canRevoke {
                Button("撤銷", action: revoke).buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal)
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as? AVCaptureVideoPreviewLayer ?? AVCaptureVideoPreviewLayer()
        }
    }
}
