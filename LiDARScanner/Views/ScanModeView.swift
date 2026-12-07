import SwiftUI

struct ScanModeView: View {
    @ObservedObject var pointCloud: ScanModel
    @ObservedObject private var language = LanguageManager.shared
    @StateObject private var gaussian = GaussianModel()
    @StateObject private var photogrammetry = PhotogrammetryModel()
    @State private var mode = 0

    var body: some View {
        Group {
            switch mode {
            case 0:
                ScannerView(model: pointCloud)
            case 1:
                GaussianScannerView(model: gaussian)
            default:
                PhotogrammetryScannerView(model: photogrammetry)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            let isLocked = pointCloud.isRecording || pointCloud.isBusy
                || gaussian.isRecording || gaussian.isBusy
                || photogrammetry.isRecording || photogrammetry.isBusy || photogrammetry.isReconstructing
            ZStack {
                Picker(L("Scan Mode"), selection: $mode) {
                    Text(L("Point Cloud")).tag(0)
                    Text(L("Gaussian Splatting")).tag(1)
                    Text(L("Photogrammetry")).tag(2)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                if !isLocked {
                    HStack(spacing: 0) {
                        modeTapSlot(target: 0)
                        modeTapSlot(target: 1)
                        modeTapSlot(target: 2)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(.ultraThinMaterial)
            .disabled(isLocked)
        }
        .onChange(of: mode) { oldValue, newValue in
            switch oldValue {
            case 0: pointCloud.leaveMode()
            case 1: gaussian.leaveMode()
            default: photogrammetry.leaveMode()
            }
            switch newValue {
            case 0: pointCloud.enterMode()
            case 1: gaussian.enterMode()
            default: photogrammetry.enterMode()
            }
        }
    }

    private func modeTapSlot(target: Int) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                if mode != target {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    mode = target
                }
            }
    }
}
